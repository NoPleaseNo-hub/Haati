package cad_csg_editor

// Core Editable Poly Mesh editor state, session cache, world<->local math, undo/redo & Scene3D drawer queries.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/handles"
import "haati:editor/undo"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

// Docking & floating placement mode for the CAD Rail + Popover Drawer inside Scene3D
CAD_Dock_Side :: enum u8 {
	Left     = 0,
	Right    = 1,
	Floating = 2,
}

// Computed screen-space geometry for the CAD Icon Rail + Popover Drawer
CAD_Drawer_Layout :: struct {
	rail_min:          im.Vec2,
	rail_max:          im.Vec2,
	drawer_min:        im.Vec2,
	drawer_max:        im.Vec2,
	drawer_opens_left: bool,
	obstruct_min:      im.Vec2,
	obstruct_max:      im.Vec2,
}

// Which sub-editor tab is active inside CAD / Modeling Mode
CAD_Workspace_Tab :: enum u8 {
	CSG_Editor  = 0, // Half-Space Boolean CSG Blockout & Red Faction Geo-Mod Destruction
	Mesh_Editor = 1, // Blender / FreeCAD Polygon Mesh Editor + Mesh -> CSG Compliance & Converter
}

// Blender / Unreal sub-object & whole-mesh selection mode (`1` = Vertex, `2` = Edge, `3` = Face, `4` = Object)
Mesh_Select_Mode :: enum u8 {
	Vertex = 0,
	Edge   = 1,
	Face   = 2,
	Object = 3, // Whole-Mesh Transform (Q/E/R moves/rotates/scales the whole mesh entity) & 2-Mesh Booleans
}

// Blender-style live operator adjustment ("Adjust Last Operation" panel)
Mesh_Active_Op :: enum u8 {
	None       = 0,
	Extrude    = 1,
	Inset      = 2,
	Bevel_Face = 3,
	Bevel_Edge = 4,
	Loop_Cut   = 5,
}

// Blender-style 1-push World Axis Constraint (`Free`, `X`, `Y`, `Z`)
Axis_Constraint :: enum u8 {
	Free = 0,
	X    = 1,
	Y    = 2,
	Z    = 3,
}

// One polygon face (3+ vertex indices in CCW outward order) in an `Editable_Poly_Mesh`
Editable_Poly_Face :: struct {
	verts: [dynamic]u32,
	uvs:   [dynamic][2]f32,
	color: [4]u8,
}

// Diagnostic report from the `Mesh -> CSG` Compliance Checker
Mesh_CSG_Compliance_Report :: struct {
	compliant:             bool,
	vert_count:            int,
	face_count:            int,
	unique_plane_count:    int,
	open_boundary_edges:   int,
	non_manifold_edges:    int,
	inverted_normal_faces: int,
	concave_face_count:    int,
	concave_vert_count:    int,
	degenerate_faces:      int,
	has_valid_volume:      bool,
	aabb_size:             [3]f32,
	// Indices of offending elements for 3D viewport highlighting
	open_edge_pairs:       [dynamic][2]u32,
	concave_verts:         [dynamic]u32,
	inverted_faces:        [dynamic]int,
}

// Dedicated Toggleable Drawers in Mesh Mode (Unreal Modeling Mode / Blender Category Rail)
CAD_Mesh_Drawer :: enum u8 {
	Shapes     = 0, // Spawn Primitives, Parametric Size/Segs, 3D Wireframe Cage
	Poly_Edit  = 1, // [1] Vert, [2] Edge, [3] Face, [4] Object + Mode-Specific Tools & Live Sliders
	Booleans   = 2, // Unreal Multi-Mesh Booleans (A+B, A-B, A&B), Plane Cut, 3D Cutter Box
	UV_Suite   = 3, // Quick UV Unwrap, Pack, Seams, Transform + Open 2D UV Editor Window
	Convert    = 4, // Save .glb/.obj to Disk, Simplify/Clean, Multi-Pass Repair, Convert Mesh <-> CSG
	Mat_Deform = 5, // Procedural Texture Studio, Physical Material DataTable & Soft Deformer Math
}

// Dedicated Toggleable Drawers in CSG Mode
CAD_CSG_Drawer :: enum u8 {
	Draw_Brushes  = 0, // Spline (1), Box (2), Extrude (3), Blast (4/B), Clip Plane (5), Soft Deform (6)
	Booleans      = 1, // Unreal Multi-CSG Booleans (A+B, A-B, A&B) + Spawn Separate CSG Volumes
	Faker_Mesh    = 2, // Faker CSG (.fmesh) Hybrid Pairing & Export
	Bake_Convert  = 3, // Convert CSG -> Editable Mesh, Bake & Save, Smart Clean, Physics/Colliders
	Mat_Deform    = 4, // Procedural Texture Studio, Physical Material DataTable & Soft Deformer Math
}

// Full copy of a CSGVolume's authored brushes, runtime hulls, analytic SDF primitives & blasts for CAD Session Undo / Redo
CSG_Volume_Snapshot :: struct {
	owner:                   engine.Transform_Handle,
	brushes:                 [dynamic]cad_csg.CSG_Brush,
	runtime_hulls:           [dynamic]cad_csg.CSG_Convex,
	analytic_prims:          [dynamic]cad_csg.CSG_Analytic_Prim,
	recorded_blasts:         [dynamic]cad_csg.CSG_Recorded_Blast,
	soft_deform_stamps:      [dynamic]cad_csg.CSG_Soft_Deform_Stamp,
	cut_material_palette:    [dynamic]engine.Asset_GUID,
	faker_slice_planes:      [dynamic][4]f32,
	kind:                    cad_csg.CSG_Volume_Kind,
	flags:                   cad_csg.CSG_Volume_Flags,
	custom_material_guid:    engine.Asset_GUID,
	damage_material_guid:    engine.Asset_GUID,
	faker_mesh_guid:         engine.Asset_GUID,
	faker_mesh_local_id:     engine.Local_ID,
	faker_material_guid:     engine.Asset_GUID,
	faker_cut_material_guid: engine.Asset_GUID,
	faker_mesh_offset:       [3]f32,
	faker_mesh_rot_deg:      [3]f32,
	faker_mesh_scale:        [3]f32,
	obj_pos:                 [3]f32,
}

@(private = "package")
_mesh_ed: struct {
	initialized:        bool,
	workspace_tab:      CAD_Workspace_Tab,

	// Slim 44px Icon Dock + Movable / Dockable / Resizable Popover Drawer in Scene3D
	drawer_open:        bool,
	drawer_pinned:      bool,
	drawer_anim_t:      f32, // 0.0 = collapsed icon dock only, 1.0 = active popover drawer slid out
	drawer_hovered:     bool,
	dragging_rail:      bool,
	drag_grab_off:      im.Vec2,
	resizing_drawer:    bool,
	resize_start_x:     f32,
	resize_start_w:     f32,
	obstruct_min:       im.Vec2,
	obstruct_max:       im.Vec2,
	obstruct_active:    bool,
	active_mesh_drawer: CAD_Mesh_Drawer,
	active_csg_drawer:  CAD_CSG_Drawer,

	// CAD Session Memory Cache state (Allocated on Enter CAD Mode, Released on Exit CAD Mode)
	cad_cache_active:   bool,

	// Shared Blender-style 1-push Axis Lock (`Free`, `X`, `Y`, `Z`)
	axis_lock:          Axis_Constraint,

	// Editable Polygon Mesh & AutoCAD 3D Wireframe Cage state (synced live to `target_owner`'s `MeshFilter`)
	target_owner:       engine.Transform_Handle,
	mesh_guid:          engine.Asset_GUID,
	verts:              [dynamic][3]f32,
	faces:              [dynamic]Editable_Poly_Face,
	wire_edges:         [dynamic][2]u32, // Explicit 3D AutoCAD Wireframe Cage edges
	wire_draw_mode:     bool,            // True when clicking in 3D places AutoCAD wireframe vertices/edges
	wire_mirror_x:      bool,            // Mirrors 3D wireframe across X=0 (for symmetric cars/vehicles!)
	wire_last_vert:     int,
	wire_tube_radius:   f32,
	lathe_segments:     int,
	mesh_color:         [4]f32,

	// Parametric Shape Creation settings (Unreal Modeling Mode `Shapes`)
	shape_dims:         [3]f32,
	shape_subdivs:      int,
	last_spawned_preset: int,

	// Sub-object selection state (`Vertex`, `Edge`, `Face`)
	select_mode:        Mesh_Select_Mode,
	selected_verts:     [dynamic]u32,
	selected_edge:      [2]u32,
	has_selected_edge:  bool,
	selected_face:      int,
	hovered_vert:       int,
	hovered_edge:       [2]u32,
	has_hovered_edge:   bool,
	hovered_face:       int,
	xray_mode:          bool, // False (default) = depth-tested wireframe & occlusion-aware front-face picking!
	local_gizmo_space:  bool, // True (default) = align sub-object gizmo with selected Face Normal / Edge tangent!

	// Interactive 3D Sub-Object Gizmo / Extrude / Intrude state
	gizmo_dragging:     bool,
	gizmo_start_pos:    [3]f32,
	drag_orig_verts:    [dynamic][3]f32,
	extrude_amount:     f32,
	inset_amount:       f32,
	bevel_amount:       f32,
	bevel_height:       f32,
	weld_distance:      f32,

	// Blender-Style Live Operator Adjustment ("Adjust Last Operation" panel)
	active_op:          Mesh_Active_Op,
	op_snap:            Mesh_Snapshot,
	has_op_snap:        bool,
	op_face_idx:        int,
	op_edge:            [2]u32,
	op_loop_axis:       int,

	// Unreal-Style 2-Mesh & 2-CSG Booleans (`A + B`, `A - B`, `A & B`) + Save to Disk
	bool_target_b:      engine.Transform_Handle,
	csg_bool_target_b:  engine.Transform_Handle,
	bool_consume_tools: bool, // Default true in UI so Tool B doesn't linger inside carved holes
	save_status:        string,
	uv_seams:           [dynamic][2]u32, // Marked UV Seam edges for unwrapping & 3D display

	// Interactive 3D Face Extrude/Tunnel & Inset Handles directly in `Mesh_Editor` mode
	pre_extrude_snap:       Mesh_Snapshot,
	has_pre_extrude_snap:   bool,
	extrude_orig_ring_loc:  [dynamic][3]f32,
	extrude_orig_norm_loc:  [3]f32,
	face_extrude_dragging:  bool,
	face_extrude_handle_pos:[3]f32,
	face_extrude_origin_w:  [3]f32,
	face_extrude_axis_w:    [3]f32,
	face_extrude_start_s:   f32,
	face_extrude_delta:     f32,
	face_inset_dragging:    bool,
	face_inset_handle_pos:  [3]f32,
	face_inset_start_dist:  f32,

	// Unreal `TriModel` / Mesh Booleans (`MshBool`) & Plane Cut (`PlnCut`) state + 3D Cutter Gizmo
	cut_plane_axis:         int, // 0=X, 1=Y, 2=Z
	cut_plane_offset:       f32,
	cut_plane_keep_neg:     bool,
	show_cut_plane_preview: bool,
	bool_box_size:          [3]f32,
	bool_box_offset:        [3]f32,
	show_cutter_box_gizmo:  bool,
	cutter_gizmo_dragging:  bool,
	cutter_gizmo_start_pos: [3]f32,
	cutter_gizmo_start_off: [3]f32,
	cutter_gizmo_start_sz:  [3]f32,
	cutter_gizmo_scale:     [3]f32,

	// Cached `Mesh -> CSG` Compliance Report
	report:             Mesh_CSG_Compliance_Report,
	report_dirty:       bool,

	// Sub-object transform mode (Move / Rotate / Scale) — follows the Scene3D W/E/R toolbar
	xform_mode:         Mesh_Xform_Mode,
	last_tool:          handles.Tool,
	gizmo_rot:          quaternion128,
	gizmo_scale:        [3]f32,
	gizmo_pivot_world:  [3]f32,

	// Multi-face selection (Shift+Click). `selected_face` stays the primary face for single-face ops.
	sel_faces:          [dynamic]int,

	// Per-frame hover state so Scene3D does not click-through-pick other objects while editing
	hover_any:          bool,

	// Pivot / Origin editing (`O`): moves the object's origin while geometry stays fixed in world
	pivot_edit:         bool,
	pivot_drag_start:   [3]f32,
	pivot_children:     [dynamic]Mesh_Child_Pos,

	// Local Undo / Redo history for Editable Poly Mesh edits (allocated in CAD Mode, released on exit).
	// CSG edits flow directly into the unified global `undo` stack via `csg_undo_sess`!
	undo_stack:         [dynamic]Mesh_Snapshot,
	redo_stack:         [dynamic]Mesh_Snapshot,
	committed:          Mesh_Snapshot,
	has_committed:      bool,
	history_owner:      engine.Transform_Handle,
	orig_mesh_pptr:     engine.PPtr, // Original persistent disk MeshFilter asset before RAM edits
	has_orig_mesh:      bool,

	csg_undo_sess:      undo.Edit_Session,
	csg_undo_owner:     engine.Transform_Handle,

	// Why the mesh could not be loaded into the editor (shown in the drawer & viewport)
	load_error:         string,

	// Simplified 1-click `.fmesh` option: when checked, converted `.fmesh` spawns as a Dynamic Rigidbody
	fmesh_make_dynamic: bool,
}

@(private = "package")
_CSG_Bool_Preview_Session :: struct {
	active:                bool,
	mode:                  int, // 0 = Union (A + B), 1 = Subtract (A - B), 2 = Intersect (A & B)
	consume_tools:         bool,
	target_a:              engine.Transform_Handle,
	tools_b:               [dynamic]engine.Transform_Handle,
	snap_a:                CSG_Volume_Snapshot,
	has_snap_a:            bool,
	snap_b0:               CSG_Volume_Snapshot,
	has_snap_b0:           bool,
	b_was_active:          [dynamic]bool,
	scene_ptr:             rawptr,
	consumed_escape_frame: u64,
}

@(private = "package")
_csg_bool_preview: _CSG_Bool_Preview_Session

Mesh_Xform_Mode :: enum u8 {
	Move   = 0,
	Rotate = 1,
	Scale  = 2,
}

Mesh_Child_Pos :: struct {
	tH:  engine.Transform_Handle,
	pos: [3]f32,
}

Mesh_Consumed_Tool :: struct {
	parent_lid: engine.Local_ID,
	live_lid:   engine.Local_ID,
	payload:    []byte,
}

// Full copy of the editable mesh for Undo / Redo
Mesh_Snapshot :: struct {
	verts:          [dynamic][3]f32,
	face_sizes:     [dynamic]u32,
	face_inds:      [dynamic]u32,
	face_uvs:       [dynamic][2]f32,
	face_cols:      [dynamic][4]u8,
	wire_edges:     [dynamic][2]u32,
	uv_seams:       [dynamic][2]u32,
	obj_pos:        [3]f32, // owner's local position (changes when the pivot / origin is edited)
	child_poses:    [dynamic]Mesh_Child_Pos, // direct children's local positions (restored with pivot undo)
	consumed_tools: [dynamic]Mesh_Consumed_Tool, // tools deleted by multi-mesh boolean (restored/re-deleted atomically)
	is_orig_asset:  bool, // true on untouched baseline snapshot so undoing to start restores original disk MeshFilter GUID
}

MESH_EDITOR_MAX_TRIS  :: 60000
MESH_EDITOR_UNDO_MAX  :: 48

@(private = "package")
_ensure_mesh_ed_init :: proc() {
	if _mesh_ed.initialized {
		if !_mesh_ed.cad_cache_active do enter_cad_mode_memory_cache()
		return
	}
	_mesh_ed.initialized        = true
	_mesh_ed.workspace_tab      = .CSG_Editor
	_mesh_ed.drawer_open        = false
	_mesh_ed.drawer_pinned      = cad_csg.csg_settings.cad_drawer_pinned
	_mesh_ed.drawer_anim_t      = 0.0
	_mesh_ed.active_mesh_drawer = .Poly_Edit
	_mesh_ed.active_csg_drawer  = .Draw_Brushes
	_mesh_ed.axis_lock          = .Free
	_mesh_ed.select_mode        = .Face
	_mesh_ed.selected_face      = -1
	_mesh_ed.hovered_vert       = -1
	_mesh_ed.hovered_face       = -1
	_mesh_ed.xray_mode          = false
	_mesh_ed.local_gizmo_space  = true
	_mesh_ed.wire_last_vert     = -1
	_mesh_ed.wire_mirror_x      = true
	_mesh_ed.wire_tube_radius   = 0.08
	_mesh_ed.lathe_segments     = 12
	_mesh_ed.shape_dims         = {2.0, 2.0, 2.0}
	_mesh_ed.shape_subdivs      = 12
	_mesh_ed.last_spawned_preset = -1
	_mesh_ed.mesh_color         = {0.76, 0.82, 0.90, 1.0}
	_mesh_ed.extrude_amount     = 0.75
	_mesh_ed.inset_amount       = 0.25
	_mesh_ed.bevel_amount       = 0.20
	_mesh_ed.bevel_height       = 0.00
	_mesh_ed.weld_distance      = 0.05
	_mesh_ed.op_face_idx        = -1
	_mesh_ed.cut_plane_axis     = 1 // Y plane
	_mesh_ed.cut_plane_offset   = 0.0
	_mesh_ed.cut_plane_keep_neg = true
	// Default Boolean Cutter Box centered at {0, 0, 0} with size {0.9, 0.9, 2.6} so it punches a clean Z-tunnel through a 2m Box!
	_mesh_ed.bool_box_size      = {0.90, 0.90, 2.60}
	_mesh_ed.bool_box_offset    = {0.0, 0.0, 0.0}
	_mesh_ed.bool_consume_tools = true
	_mesh_ed.cutter_gizmo_scale = {1, 1, 1}
	_mesh_ed.report_dirty       = true
	_mesh_ed.gizmo_rot          = quaternion128(1)
	_mesh_ed.gizmo_scale        = {1, 1, 1}
	_mesh_ed.last_tool          = .Translate

	enter_cad_mode_memory_cache()
}

// ============================================================================
// CAD MODE SESSION MEMORY CACHE (ALLOCATE ON ENTER CAD MODE, RELEASE ON EXIT)
// ============================================================================

// Allocates the dedicated CAD Session Memory Cache when entering `CAD_Blockout` mode.
enter_cad_mode_memory_cache :: proc() {
	if !_mesh_ed.initialized {
		_ensure_mesh_ed_init()
		return
	}
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	if _mesh_ed.cad_cache_active {
		// Clear any stale undo/redo history from a previous session so entering CAD mode starts fresh
		for &s in _mesh_ed.undo_stack do _snapshot_free(&s)
		clear(&_mesh_ed.undo_stack)
		for &s in _mesh_ed.redo_stack do _snapshot_free(&s)
		clear(&_mesh_ed.redo_stack)
		undo.edit_session_abort(&_mesh_ed.csg_undo_sess)
		_mesh_ed.csg_undo_owner = {}
		return
	}

	if _mesh_ed.verts == nil                 do _mesh_ed.verts                 = make([dynamic][3]f32, 0, 64)
	if _mesh_ed.faces == nil                 do _mesh_ed.faces                 = make([dynamic]Editable_Poly_Face, 0, 64)
	if _mesh_ed.wire_edges == nil            do _mesh_ed.wire_edges            = make([dynamic][2]u32, 0, 64)
	if _mesh_ed.uv_seams == nil              do _mesh_ed.uv_seams              = make([dynamic][2]u32, 0, 32)
	if _mesh_ed.selected_verts == nil        do _mesh_ed.selected_verts        = make([dynamic]u32, 0, 32)
	if _mesh_ed.drag_orig_verts == nil       do _mesh_ed.drag_orig_verts       = make([dynamic][3]f32, 0, 64)
	if _mesh_ed.extrude_orig_ring_loc == nil do _mesh_ed.extrude_orig_ring_loc = make([dynamic][3]f32, 0, 16)
	if _mesh_ed.report.open_edge_pairs == nil do _mesh_ed.report.open_edge_pairs = make([dynamic][2]u32, 0, 32)
	if _mesh_ed.report.concave_verts == nil   do _mesh_ed.report.concave_verts   = make([dynamic]u32, 0, 32)
	if _mesh_ed.report.inverted_faces == nil  do _mesh_ed.report.inverted_faces  = make([dynamic]int, 0, 32)
	if _mesh_ed.sel_faces == nil             do _mesh_ed.sel_faces             = make([dynamic]int, 0, 16)
	if _mesh_ed.pivot_children == nil        do _mesh_ed.pivot_children        = make([dynamic]Mesh_Child_Pos, 0, 8)
	if _mesh_ed.undo_stack == nil            do _mesh_ed.undo_stack            = make([dynamic]Mesh_Snapshot, 0, MESH_EDITOR_UNDO_MAX + 1)
	if _mesh_ed.redo_stack == nil            do _mesh_ed.redo_stack            = make([dynamic]Mesh_Snapshot, 0, MESH_EDITOR_UNDO_MAX + 1)

	_mesh_ed.cad_cache_active = true
}

// Releases 100% of the CAD Session Memory Cache (Mesh & CSG Undo/Redo snapshots and working buffers)
// when exiting `CAD_Blockout` mode so 0 bytes are held when not editing meshes/CSG!
release_cad_mode_memory_cache :: proc() {
	if !_mesh_ed.initialized do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	_clear_active_op()
	if _mesh_ed.has_pre_extrude_snap {
		_snapshot_free(&_mesh_ed.pre_extrude_snap)
		_mesh_ed.has_pre_extrude_snap = false
	}

	// Free all Mesh Undo/Redo snapshots
	for &s in _mesh_ed.undo_stack do _snapshot_free(&s)
	delete(_mesh_ed.undo_stack)
	_mesh_ed.undo_stack = nil

	for &s in _mesh_ed.redo_stack do _snapshot_free(&s)
	delete(_mesh_ed.redo_stack)
	_mesh_ed.redo_stack = nil

	if _mesh_ed.has_committed {
		_snapshot_free(&_mesh_ed.committed)
		_mesh_ed.has_committed = false
	}
	_mesh_ed.history_owner = {}

	// Abort any uncommitted CSG/faker edit sessions cleanly
	undo.edit_session_abort(&_mesh_ed.csg_undo_sess)
	_mesh_ed.csg_undo_owner = {}
	undo.edit_session_abort(&_ed.faker_gizmo_undo_sess)
	_ed.faker_gizmo_dragging = false

	// Free editable mesh working buffers
	_clear_editable_mesh()
	delete(_mesh_ed.verts);                 _mesh_ed.verts = nil
	delete(_mesh_ed.faces);                 _mesh_ed.faces = nil
	delete(_mesh_ed.wire_edges);            _mesh_ed.wire_edges = nil
	delete(_mesh_ed.uv_seams);              _mesh_ed.uv_seams = nil
	delete(_mesh_ed.selected_verts);        _mesh_ed.selected_verts = nil
	delete(_mesh_ed.drag_orig_verts);       _mesh_ed.drag_orig_verts = nil
	delete(_mesh_ed.extrude_orig_ring_loc); _mesh_ed.extrude_orig_ring_loc = nil
	delete(_mesh_ed.report.open_edge_pairs); _mesh_ed.report.open_edge_pairs = nil
	delete(_mesh_ed.report.concave_verts);   _mesh_ed.report.concave_verts = nil
	delete(_mesh_ed.report.inverted_faces);  _mesh_ed.report.inverted_faces = nil
	delete(_mesh_ed.sel_faces);             _mesh_ed.sel_faces = nil
	delete(_mesh_ed.pivot_children);        _mesh_ed.pivot_children = nil

	_uv_ed_release_cache()
	_ed_release_orig_source_cache()

	_mesh_ed.gizmo_dragging        = false
	_mesh_ed.face_extrude_dragging = false
	_mesh_ed.face_inset_dragging   = false
	_mesh_ed.cutter_gizmo_dragging = false
	_mesh_ed.target_owner          = {}
	_mesh_ed.cad_cache_active      = false
}

// Queries the active state, undo/redo counts, and memory footprint (in bytes) of the CAD Session Memory Cache.
cad_mode_memory_cache_stats :: proc() -> (active: bool, mesh_undo_count, mesh_redo_count, csg_undo_count, csg_redo_count, bytes_used: int) {
	if !_mesh_ed.initialized || !_mesh_ed.cad_cache_active {
		return false, 0, 0, 0, 0, 0
	}
	active          = true
	mesh_undo_count = len(_mesh_ed.undo_stack)
	mesh_redo_count = len(_mesh_ed.redo_stack)
	if us := undo.get(); us != nil {
		csg_undo_count = us.top
		csg_redo_count = max(len(us.items) - us.top, 0)
	}

	snap_bytes :: proc(s: Mesh_Snapshot) -> int {
		return cap(s.verts) * size_of([3]f32) +
		       cap(s.face_sizes) * size_of(u32) +
		       cap(s.face_inds) * size_of(u32) +
		       cap(s.face_uvs) * size_of([2]f32) +
		       cap(s.face_cols) * size_of([4]u8) +
		       cap(s.wire_edges) * size_of([2]u32) +
		       size_of(Mesh_Snapshot)
	}

	bytes_used += cap(_mesh_ed.verts) * size_of([3]f32)
	bytes_used += cap(_mesh_ed.faces) * size_of(Editable_Poly_Face)
	for f in _mesh_ed.faces {
		bytes_used += cap(f.verts) * size_of(u32) + cap(f.uvs) * size_of([2]f32)
	}
	for s in _mesh_ed.undo_stack do bytes_used += snap_bytes(s)
	for s in _mesh_ed.redo_stack do bytes_used += snap_bytes(s)
	if _mesh_ed.has_committed    do bytes_used += snap_bytes(_mesh_ed.committed)
	if _mesh_ed.has_op_snap      do bytes_used += snap_bytes(_mesh_ed.op_snap)
	return
}

// ============================================================================
// WORLD <-> MESH-LOCAL SPACE (verts are stored in the owner's local mesh space;
// the GPU mesh is drawn with the owner's full TRS, so picking & gizmos must be too)
// ============================================================================

@(private = "package")
_mesh_model :: proc() -> (m: matrix[4, 4]f32, inv: matrix[4, 4]f32) {
	tw := engine.transform_world(_mesh_ed.target_owner)
	sc := tw.scale
	// Guard against zero scale so the inverse never explodes
	for i in 0 ..< 3 do if abs(sc[i]) < 1e-5 do sc[i] = 1e-5
	m = engine.trs_matrix(tw.position, tw.rotation, sc)
	inv = linalg.inverse(m)
	return
}

@(private = "package")
_xf_point :: #force_inline proc(m: matrix[4, 4]f32, p: [3]f32) -> [3]f32 {
	v := m * [4]f32{p.x, p.y, p.z, 1}
	return v.xyz
}

@(private = "package")
_xf_vec :: #force_inline proc(m: matrix[4, 4]f32, d: [3]f32) -> [3]f32 {
	v := m * [4]f32{d.x, d.y, d.z, 0}
	return v.xyz
}

// ============================================================================
// UNDO / REDO HISTORY (MESH & CSG IN CAD SESSION MEMORY CACHE)
// ============================================================================

@(private = "package")
_snapshot_take :: proc() -> Mesh_Snapshot {
	if !_mesh_ed.cad_cache_active do enter_cad_mode_memory_cache()
	alloc := runtime.default_allocator()
	s: Mesh_Snapshot
	s.verts      = make([dynamic][3]f32, len(_mesh_ed.verts), alloc)
	copy(s.verts[:], _mesh_ed.verts[:])
	s.face_sizes = make([dynamic]u32, 0, len(_mesh_ed.faces), alloc)
	s.face_inds  = make([dynamic]u32, 0, len(_mesh_ed.faces) * 4, alloc)
	s.face_uvs   = make([dynamic][2]f32, 0, len(_mesh_ed.faces) * 4, alloc)
	s.face_cols  = make([dynamic][4]u8, 0, len(_mesh_ed.faces), alloc)
	for &f in _mesh_ed.faces {
		_ensure_face_uvs(&f)
		append(&s.face_sizes, u32(len(f.verts)))
		append(&s.face_inds, ..f.verts[:])
		append(&s.face_uvs, ..f.uvs[:])
		append(&s.face_cols, f.color)
	}
	s.wire_edges = make([dynamic][2]u32, len(_mesh_ed.wire_edges), alloc)
	copy(s.wire_edges[:], _mesh_ed.wire_edges[:])
	s.uv_seams   = make([dynamic][2]u32, len(_mesh_ed.uv_seams), alloc)
	copy(s.uv_seams[:], _mesh_ed.uv_seams[:])
	if w := engine.ctx_world(); w != nil && _mesh_ed.target_owner != {} {
		if t := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.target_owner)); t != nil {
			s.obj_pos = t.position
			if len(t.children) > 0 {
				s.child_poses = make([dynamic]Mesh_Child_Pos, 0, len(t.children), alloc)
				for c in t.children {
					if ct := engine.pool_get(&w.transforms, c.handle); ct != nil {
						append(&s.child_poses, Mesh_Child_Pos{tH = engine.Transform_Handle(c.handle), pos = ct.position})
					}
				}
			}
		}
	}
	return s
}

@(private = "package")
_snapshot_free :: proc(s: ^Mesh_Snapshot) {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	delete(s.verts)
	delete(s.face_sizes)
	delete(s.face_inds)
	delete(s.face_uvs)
	delete(s.face_cols)
	delete(s.wire_edges)
	delete(s.uv_seams)
	delete(s.child_poses)
	for &ct in s.consumed_tools {
		delete(ct.payload)
	}
	delete(s.consumed_tools)
	s^ = {}
}

@(private = "package")
_snapshot_restore :: proc(s: Mesh_Snapshot, restore_obj_pos: bool) {
	if !_mesh_ed.cad_cache_active do enter_cad_mode_memory_cache()
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	for &f in _mesh_ed.faces {
		delete(f.verts)
		if f.uvs != nil do delete(f.uvs)
	}
	clear(&_mesh_ed.faces)
	clear(&_mesh_ed.verts)
	clear(&_mesh_ed.wire_edges)
	clear(&_mesh_ed.uv_seams)
	append(&_mesh_ed.verts, ..s.verts[:])
	off := 0
	for sz, i in s.face_sizes {
		n := int(sz)
		face_uvs: [][2]f32 = nil
		if len(s.face_uvs) >= off + n {
			face_uvs = s.face_uvs[off:off + n]
		}
		_add_poly_face(s.face_inds[off:off + n], s.face_cols[i], uvs = face_uvs)
		off += n
	}
	append(&_mesh_ed.wire_edges, ..s.wire_edges[:])
	append(&_mesh_ed.uv_seams, ..s.uv_seams[:])
	_mesh_clear_sub_selection()

	if restore_obj_pos {
		if w := engine.ctx_world(); w != nil && _mesh_ed.target_owner != {} {
			if t := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.target_owner)); t != nil {
				t.position = s.obj_pos
				engine.wg_mark_transform_dirty(engine.Handle(_mesh_ed.target_owner))
			}
			for cp in s.child_poses {
				if ct := engine.pool_get(&w.transforms, engine.Handle(cp.tH)); ct != nil {
					ct.position = cp.pos
					engine.wg_mark_transform_dirty(engine.Handle(cp.tH))
				}
			}
		}
	}
}

@(private = "package")
_csg_snapshot_take :: proc(vol: ^cad_csg.CSGVolume) -> CSG_Volume_Snapshot {
	if !_mesh_ed.cad_cache_active do enter_cad_mode_memory_cache()
	alloc := runtime.default_allocator()
	s: CSG_Volume_Snapshot
	if vol == nil do return s
	s.owner = engine.Transform_Handle(vol.owner)

	if len(vol.brushes) > 0 {
		s.brushes = make([dynamic]cad_csg.CSG_Brush, len(vol.brushes), alloc)
		for b, i in vol.brushes {
			cb := b
			if len(b.name) > 0 {
				cb.name = strings.clone(b.name, alloc)
			}
			if len(b.profile_points) > 0 {
				cb.profile_points = make([dynamic]cad_csg.CSG_Profile_Point, len(b.profile_points), alloc)
				copy(cb.profile_points[:], b.profile_points[:])
			} else {
				cb.profile_points = nil
			}
			s.brushes[i] = cb
		}
	}
	if len(vol.runtime_hulls) > 0 {
		s.runtime_hulls = make([dynamic]cad_csg.CSG_Convex, 0, len(vol.runtime_hulls), alloc)
		for h in vol.runtime_hulls {
			append(&s.runtime_hulls, cad_csg.convex_clone(h, alloc))
		}
	}
	if len(vol.recorded_blasts) > 0 {
		s.recorded_blasts = make([dynamic]cad_csg.CSG_Recorded_Blast, len(vol.recorded_blasts), alloc)
		copy(s.recorded_blasts[:], vol.recorded_blasts[:])
	}
	if len(vol.analytic_prims) > 0 {
		s.analytic_prims = make([dynamic]cad_csg.CSG_Analytic_Prim, len(vol.analytic_prims), alloc)
		copy(s.analytic_prims[:], vol.analytic_prims[:])
	}
	if len(vol.soft_deform_stamps) > 0 {
		s.soft_deform_stamps = make([dynamic]cad_csg.CSG_Soft_Deform_Stamp, len(vol.soft_deform_stamps), alloc)
		copy(s.soft_deform_stamps[:], vol.soft_deform_stamps[:])
	}
	if len(vol.cut_material_palette) > 0 {
		s.cut_material_palette = make([dynamic]engine.Asset_GUID, len(vol.cut_material_palette), alloc)
		copy(s.cut_material_palette[:], vol.cut_material_palette[:])
	}
	if fk := cad_csg.csg_faker(vol); fk != nil {
		if len(fk.slice_planes) > 0 {
			s.faker_slice_planes = make([dynamic][4]f32, len(fk.slice_planes), alloc)
			copy(s.faker_slice_planes[:], fk.slice_planes[:])
		}
		s.faker_mesh_guid     = fk.mesh_guid
		s.faker_mesh_local_id = fk.mesh_local_id
		s.faker_material_guid = fk.material_guid
		s.faker_mesh_offset   = fk.mesh_offset
		s.faker_mesh_rot_deg  = fk.mesh_rot_deg
		s.faker_mesh_scale    = fk.mesh_scale
	} else {
		s.faker_mesh_scale = {1, 1, 1}
	}
	s.kind                    = vol.kind
	s.flags                   = vol.flags
	s.custom_material_guid    = vol.custom_material_guid
	s.damage_material_guid    = vol.damage_material_guid
	s.faker_cut_material_guid = vol.faker_cut_material_guid
	if w := engine.ctx_world(); w != nil && s.owner != {} {
		if t := engine.pool_get(&w.transforms, engine.Handle(s.owner)); t != nil {
			s.obj_pos = t.position
		}
	}
	return s
}

@(private = "package")
_csg_snapshot_free :: proc(s: ^CSG_Volume_Snapshot) {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	for &b in s.brushes {
		if len(b.name) > 0 do delete(b.name)
		if b.profile_points != nil do delete(b.profile_points)
	}
	delete(s.brushes)
	for &h in s.runtime_hulls do cad_csg.convex_destroy(&h)
	delete(s.runtime_hulls)
	delete(s.analytic_prims)
	delete(s.recorded_blasts)
	delete(s.soft_deform_stamps)
	delete(s.cut_material_palette)
	delete(s.faker_slice_planes)
	s^ = {}
}

@(private = "package")
_csg_snapshot_restore :: proc(s: CSG_Volume_Snapshot) {
	w := engine.ctx_world()
	if w == nil || s.owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(s.owner)) do return
	_, vol := engine.transform_get_comp(s.owner, cad_csg.CSGVolume)
	if vol == nil do return

	// Release live physics bodies, glass pane bodies, and GPU deform buffers BEFORE mutating component arrays.
	cad_csg.csg_volume_free_runtime(vol, clear_recorded_blasts = false)

	vol_alloc := context.allocator
	cad_csg.csg_volume_clear_brushes(vol)
	b_alloc := vol.brushes.allocator if (vol.brushes != nil && vol.brushes.allocator.procedure != nil) else vol_alloc
	for b in s.brushes {
		cb := b
		if len(b.name) > 0 do cb.name = strings.clone(b.name, b_alloc)
		if len(b.profile_points) > 0 {
			cb.profile_points = make([dynamic]cad_csg.CSG_Profile_Point, len(b.profile_points), b_alloc)
			copy(cb.profile_points[:], b.profile_points[:])
		} else {
			cb.profile_points = nil
		}
		append(&vol.brushes, cb)
	}

	if vol.runtime_hulls != nil {
		for &h in vol.runtime_hulls do cad_csg.convex_destroy(&h)
		clear(&vol.runtime_hulls)
	} else if len(s.runtime_hulls) > 0 {
		vol.runtime_hulls = make([dynamic]cad_csg.CSG_Convex, 0, len(s.runtime_hulls), vol_alloc)
	}
	for h in s.runtime_hulls {
		append(&vol.runtime_hulls, cad_csg.convex_clone(h, vol_alloc))
	}

	if vol.analytic_prims != nil {
		clear(&vol.analytic_prims)
	} else if len(s.analytic_prims) > 0 {
		vol.analytic_prims = make([dynamic]cad_csg.CSG_Analytic_Prim, 0, len(s.analytic_prims), vol_alloc)
	}
	for ap in s.analytic_prims {
		append(&vol.analytic_prims, ap)
	}

	clear(&vol.recorded_blasts)
	for rb in s.recorded_blasts {
		append(&vol.recorded_blasts, rb)
	}

	if vol.soft_deform_stamps != nil {
		clear(&vol.soft_deform_stamps)
	} else if len(s.soft_deform_stamps) > 0 {
		vol.soft_deform_stamps = make([dynamic]cad_csg.CSG_Soft_Deform_Stamp, 0, len(s.soft_deform_stamps), runtime.default_allocator())
	}
	for sd in s.soft_deform_stamps {
		append(&vol.soft_deform_stamps, sd)
	}

	if vol.cut_material_palette != nil {
		clear(&vol.cut_material_palette)
	} else if len(s.cut_material_palette) > 0 {
		vol.cut_material_palette = make([dynamic]engine.Asset_GUID, 0, len(s.cut_material_palette), runtime.default_allocator())
	}
	for mg in s.cut_material_palette {
		append(&vol.cut_material_palette, mg)
	}
	vol.kind                    = s.kind
	vol.flags                   = s.flags
	vol.custom_material_guid    = s.custom_material_guid
	vol.damage_material_guid    = s.damage_material_guid
	vol.faker_cut_material_guid = s.faker_cut_material_guid
	need_faker := s.kind == .Faker_Mesh || !engine.asset_guid_is_empty(s.faker_mesh_guid) || len(s.faker_slice_planes) > 0
	if need_faker {
		fk := cad_csg.csg_ensure_faker(vol)
		if fk.slice_planes != nil {
			clear(&fk.slice_planes)
		} else if len(s.faker_slice_planes) > 0 {
			fk.slice_planes = make([dynamic][4]f32, 0, len(s.faker_slice_planes), runtime.default_allocator())
		}
		for sp in s.faker_slice_planes {
			append(&fk.slice_planes, sp)
		}
		fk.mesh_guid     = s.faker_mesh_guid
		fk.mesh_local_id = s.faker_mesh_local_id
		fk.material_guid = s.faker_material_guid
		fk.mesh_offset   = s.faker_mesh_offset
		fk.mesh_rot_deg  = s.faker_mesh_rot_deg
		fk.mesh_scale    = s.faker_mesh_scale
	} else {
		cad_csg.csg_free_faker_data(vol)
	}
	if t := engine.pool_get(&w.transforms, engine.Handle(s.owner)); t != nil {
		t.position = s.obj_pos
	}

	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)
	if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true
}

@(private = "package")
csg_history_reset :: proc(vol: ^cad_csg.CSGVolume) {
	_ = vol
	undo.edit_session_abort(&_mesh_ed.csg_undo_sess)
	_mesh_ed.csg_undo_owner = {}
}

@(private = "package")
csg_history_ensure_baseline :: proc(vol: ^cad_csg.CSGVolume) {
	if vol == nil do return
	w := engine.ctx_world()
	owner := engine.Transform_Handle(vol.owner)
	if w == nil || owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return
	if undo.edit_session_active(&_mesh_ed.csg_undo_sess) {
		if _mesh_ed.csg_undo_owner == owner do return
		undo.edit_session_abort(&_mesh_ed.csg_undo_sess)
		_mesh_ed.csg_undo_owner = {}
	}
	vol_h, _ := engine.transform_get_comp(owner, cad_csg.CSGVolume)
	tr := engine.pool_get(&w.transforms, engine.Handle(owner))
	if vol_h.handle == {} || tr == nil do return
	_mesh_ed.csg_undo_sess = undo.edit_session_begin({
		undo.edit_target_transform(owner, &tr.position, typeid_of([3]f32)),
		undo.edit_target_whole(vol_h.handle),
	}, "Edit CSG")
	_mesh_ed.csg_undo_owner = owner
}

@(private = "package")
csg_history_commit :: proc(vol: ^cad_csg.CSGVolume) {
	_ = vol
	if undo.edit_session_active(&_mesh_ed.csg_undo_sess) {
		undo.edit_session_end(&_mesh_ed.csg_undo_sess)
	}
	_mesh_ed.csg_undo_owner = {}
}

@(private = "package")
_clear_active_op :: proc() {
	if _mesh_ed.has_op_snap {
		_snapshot_free(&_mesh_ed.op_snap)
		_mesh_ed.has_op_snap = false
	}
	_mesh_ed.active_op   = .None
	_mesh_ed.op_face_idx = -1
}

@(private = "package")
_begin_active_op :: proc(op: Mesh_Active_Op) {
	if _mesh_ed.has_op_snap {
		_snapshot_free(&_mesh_ed.op_snap)
		_mesh_ed.has_op_snap = false
	}
	_mesh_ed.op_snap     = _snapshot_take()
	_mesh_ed.has_op_snap = true
	_mesh_ed.active_op   = op
	_mesh_ed.op_face_idx = _mesh_ed.selected_face
	_mesh_ed.op_edge     = _mesh_ed.selected_edge
}

@(private = "package")
_history_reset :: proc() {
	if !_mesh_ed.cad_cache_active do enter_cad_mode_memory_cache()
	_clear_active_op()
	for &s in _mesh_ed.undo_stack do _snapshot_free(&s)
	clear(&_mesh_ed.undo_stack)
	for &s in _mesh_ed.redo_stack do _snapshot_free(&s)
	clear(&_mesh_ed.redo_stack)
	if _mesh_ed.has_committed do _snapshot_free(&_mesh_ed.committed)
	_mesh_ed.committed               = _snapshot_take()
	_mesh_ed.committed.is_orig_asset = _mesh_ed.has_orig_mesh
	_mesh_ed.has_committed           = true
	_mesh_ed.history_owner           = _mesh_ed.target_owner
}

// Called after every finished edit: pushes the previous committed state onto the undo stack.
@(private = "package")
_history_commit :: proc() {
	if !_mesh_ed.cad_cache_active do enter_cad_mode_memory_cache()
	if !_mesh_ed.has_committed || _mesh_ed.history_owner != _mesh_ed.target_owner {
		_history_reset()
		return
	}
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	append(&_mesh_ed.undo_stack, _mesh_ed.committed)
	if len(_mesh_ed.undo_stack) > MESH_EDITOR_UNDO_MAX {
		_snapshot_free(&_mesh_ed.undo_stack[0])
		ordered_remove(&_mesh_ed.undo_stack, 0)
	}
	for &s in _mesh_ed.redo_stack do _snapshot_free(&s)
	clear(&_mesh_ed.redo_stack)
	_mesh_ed.committed = _snapshot_take()
}

@(private = "file")
_mesh_editor_undo_context_active :: proc() -> bool {
	if _mesh_ed.cad_cache_active && _mesh_ed.workspace_tab == .Mesh_Editor do return true
	// Also route Ctrl+Z / Ctrl+Shift+Z to mesh/UV history whenever the standalone UV Editor
	// window is open (even outside CAD Mode or in CAD CSG tab!).
	if _uv_ed.initialized && _uv_ed.last_drawn_frame > 0 && im.GetFrameCount() <= _uv_ed.last_drawn_frame + 1 {
		return true
	}
	return false
}

mesh_editor_can_undo :: proc() -> bool {
	_ensure_mesh_ed_init()
	if !_mesh_editor_undo_context_active() do return false
	if _mesh_ed.target_owner == {} || _mesh_ed.target_owner != engine.inspector_active_selection() do return false
	return _mesh_ed.history_owner == _mesh_ed.target_owner && len(_mesh_ed.undo_stack) > 0
}

mesh_editor_can_redo :: proc() -> bool {
	_ensure_mesh_ed_init()
	if !_mesh_editor_undo_context_active() do return false
	if _mesh_ed.target_owner == {} || _mesh_ed.target_owner != engine.inspector_active_selection() do return false
	return _mesh_ed.history_owner == _mesh_ed.target_owner && len(_mesh_ed.redo_stack) > 0
}

mesh_editor_undo :: proc() {
	if !mesh_editor_can_undo() do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	_clear_active_op()
	cur := _mesh_ed.committed
	// Atomically restore any tool meshes consumed by this step (e.g. 2-Mesh Boolean).
	if len(cur.consumed_tools) > 0 {
		if scene := engine.sm_scene_get_active(); scene != nil {
			w := engine.ctx_world()
			for &ct in cur.consumed_tools {
				if len(ct.payload) == 0 do continue
				parent_h := engine.Transform_Handle(scene.root.handle)
				if ct.parent_lid != 0 {
					if ph, ok := engine.scene_find_outer_transform_local_id(scene, ct.parent_lid); ok {
						parent_h = ph
					}
				}
				if pasted := engine.scene_paste_subtree(ct.payload, parent_h); pasted != {} && w != nil {
					if pt := engine.pool_get(&w.transforms, engine.Handle(pasted)); pt != nil {
						ct.live_lid = pt.local_id
					}
				}
			}
			scene.dirty = true
		}
	}
	target := pop(&_mesh_ed.undo_stack)
	append(&_mesh_ed.redo_stack, cur)
	_mesh_ed.committed = target
	_snapshot_restore(target, target.obj_pos != cur.obj_pos)
	if target.is_orig_asset && _mesh_ed.has_orig_mesh {
		if w := engine.ctx_world(); w != nil && _mesh_ed.target_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) {
			if _, mf := engine.transform_get_comp(_mesh_ed.target_owner, engine.MeshFilter); mf != nil {
				mf.mesh = _mesh_ed.orig_mesh_pptr
			}
		}
		_mesh_ed.report_dirty = true
	} else {
		_rebuild_editable_mesh_gpu(commit = false)
	}
	_evaluate_mesh_csg_compliance()
}

mesh_editor_redo :: proc() {
	if !mesh_editor_can_redo() do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	_clear_active_op()
	cur := _mesh_ed.committed
	target := pop(&_mesh_ed.redo_stack)
	// Atomically re-consume tool meshes deleted by this step (e.g. 2-Mesh Boolean).
	if len(target.consumed_tools) > 0 {
		if scene := engine.sm_scene_get_active(); scene != nil {
			for &ct in target.consumed_tools {
				if ct.live_lid == 0 do continue
				if th, ok := engine.scene_find_outer_transform_local_id(scene, ct.live_lid); ok {
					engine.transform_destroy(th)
				}
			}
			scene.dirty = true
		}
	}
	append(&_mesh_ed.undo_stack, cur)
	_mesh_ed.committed = target
	_snapshot_restore(target, target.obj_pos != cur.obj_pos)
	_rebuild_editable_mesh_gpu(commit = false)
	_evaluate_mesh_csg_compliance()
}

// Real source location of each CAD sub-tool's implementation, for Right-Click -> "Jump to Tool Script"
// (used by the Scene3D Tools bar so its jump targets never go stale).
tool_impl_location :: proc(tool: CAD_Sub_Tool) -> runtime.Source_Code_Location {
	switch tool {
	case .Spline_Poly_Sketch: return #location(_update_and_draw_spline_sketch_tool)
	case .Box_Primitive:      return #location(_update_and_draw_box_primitive_tool)
	case .Face_Push_Pull:     return #location(_update_and_draw_face_push_pull)
	case .Mesh_Stamp:         return #location(_update_and_draw_mesh_stamp_tool)
	case .Clip_Brush_Plane:   return #location(_update_and_draw_clip_plane_tool)
	case .Soft_Deform_Brush:  return #location(_update_and_draw_soft_deform_brush_tool)
	}
	return #location(_update_and_draw_spline_sketch_tool)
}

// ============================================================================
// PUBLIC QUERIES USED BY THE SCENE VIEW (picking, hotkeys, Edit menu routing)
// ============================================================================

// True when Scene3D is in CAD Mode -> Mesh Editor in a sub-object mode (Vertex / Edge / Face):
// the scene view then routes Delete / Undo / 1-2-3 to the mesh editor and hides the whole-object transform gizmo.
// When `_mesh_ed.select_mode == .Object`, returns `false` so Scene3D's standard Q/E/R object gizmo transforms the whole mesh!
mesh_editor_owns_viewport :: proc() -> bool {
	_ensure_mesh_ed_init()
	if hooks.rig_get_viewport_mode() != .CAD_Blockout || _mesh_ed.workspace_tab != .Mesh_Editor do return false
	if _mesh_ed.select_mode == .Object && !_mesh_ed.wire_draw_mode && !_mesh_ed.pivot_edit && !_mesh_ed.show_cutter_box_gizmo {
		return false
	}
	w := engine.ctx_world()
	if w == nil || _mesh_ed.target_owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) do return false
	return len(_mesh_ed.verts) > 0 || _mesh_ed.wire_draw_mode
}

// True while the pointer is over a vertex / edge / face of the edited mesh (or a sub-object drag is active)
// so the scene view does not click-through-select other objects.
mesh_editor_wants_mouse :: proc() -> bool {
	if !mesh_editor_owns_viewport() do return false
	return _mesh_ed.hover_any || _mesh_ed.gizmo_dragging || _mesh_ed.face_extrude_dragging || _mesh_ed.face_inset_dragging || _mesh_ed.cutter_gizmo_dragging || _mesh_ed.wire_draw_mode
}

mesh_editor_has_sub_selection :: proc() -> bool {
	_ensure_mesh_ed_init()
	switch _mesh_ed.select_mode {
	case .Vertex: return len(_mesh_ed.selected_verts) > 0
	case .Edge:   return _mesh_ed.has_selected_edge
	case .Face:   return _mesh_ed.selected_face >= 0 || len(_mesh_ed.sel_faces) > 0
	case .Object: return false
	}
	return false
}

@(private = "package")
_mesh_clear_sub_selection :: proc() {
	clear(&_mesh_ed.selected_verts)
	clear(&_mesh_ed.sel_faces)
	_mesh_ed.selected_face     = -1
	_mesh_ed.has_selected_edge = false
}

@(private = "package")
_face_is_selected :: proc(fi: int) -> bool {
	if fi == _mesh_ed.selected_face do return true
	for sf in _mesh_ed.sel_faces do if sf == fi do return true
	return false
}

// Deletes the selected vertices' faces / the selected edge's faces / the selected faces, then
// compacts unused vertices. Routed from `Edit -> Delete` (Delete key) while the mesh editor owns Scene3D.
mesh_editor_delete_selection :: proc() {
	_ensure_mesh_ed_init()
	if !mesh_editor_has_sub_selection() do return
	_clear_active_op()
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	kill := make([]bool, len(_mesh_ed.faces), context.temp_allocator)
	for f, fi in _mesh_ed.faces {
		switch _mesh_ed.select_mode {
		case .Vertex:
			outer: for vi in f.verts {
				for sv in _mesh_ed.selected_verts do if sv == vi { kill[fi] = true; break outer }
			}
		case .Edge:
			m := len(f.verts)
			for i in 0 ..< m {
				u, v := f.verts[i], f.verts[(i + 1) % m]
				e := _mesh_ed.selected_edge
				if (u == e[0] && v == e[1]) || (u == e[1] && v == e[0]) { kill[fi] = true; break }
			}
		case .Face:
			kill[fi] = _face_is_selected(fi)
		case .Object:
		}
	}
	// Also drop wireframe edges touching deleted vertices in Vertex mode
	if _mesh_ed.select_mode == .Vertex {
		for i := len(_mesh_ed.wire_edges) - 1; i >= 0; i -= 1 {
			e := _mesh_ed.wire_edges[i]
			for sv in _mesh_ed.selected_verts {
				if sv == e[0] || sv == e[1] { ordered_remove(&_mesh_ed.wire_edges, i); break }
			}
		}
	}
	for fi := len(_mesh_ed.faces) - 1; fi >= 0; fi -= 1 {
		if kill[fi] {
			delete(_mesh_ed.faces[fi].verts)
			if _mesh_ed.faces[fi].uvs != nil do delete(_mesh_ed.faces[fi].uvs)
			ordered_remove(&_mesh_ed.faces, fi)
		}
	}
	_ = _compact_unused_vertices()
	_mesh_clear_sub_selection()
	_rebuild_editable_mesh_gpu()
}

// Moves the owner's origin (pivot) to `new_world` while keeping the geometry (and child objects)
// exactly where they are in the world.
@(private = "package")
_mesh_set_origin_world :: proc(new_world: [3]f32, commit := true) {
	w := engine.ctx_world()
	if w == nil || _mesh_ed.target_owner == {} do return
	t := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.target_owner))
	if t == nil do return

	_, inv := _mesh_model()
	cur_world := engine.transform_world(_mesh_ed.target_owner).position
	local_off := _xf_vec(inv, new_world - cur_world)

	kids := make([dynamic]Mesh_Child_Pos, 0, len(t.children), context.temp_allocator)
	for c in t.children {
		ch := engine.Transform_Handle(c.handle)
		if engine.pool_valid(&w.transforms, c.handle) {
			append(&kids, Mesh_Child_Pos{ch, engine.transform_world(ch).position})
		}
	}
	for &v in _mesh_ed.verts do v -= local_off
	engine.transform_set_world_position(_mesh_ed.target_owner, new_world)
	for k in kids do engine.transform_set_world_position(k.tH, k.pos)
	_rebuild_editable_mesh_gpu(commit = commit)
}

@(private = "package")
_mesh_geometry_world_bounds :: proc() -> (lo, hi, center: [3]f32, ok: bool) {
	if len(_mesh_ed.verts) == 0 do return
	m, _ := _mesh_model()
	for v, i in _mesh_ed.verts {
		p := _xf_point(m, v)
		if i == 0 { lo = p; hi = p } else { lo = linalg.min(lo, p); hi = linalg.max(hi, p) }
	}
	return lo, hi, (lo + hi) * 0.5, true
}

// Unique vertex indices affected by the current sub-object selection
@(private = "package")
_collect_active_verts :: proc(out: ^[dynamic]u32) {
	seen := make(map[u32]bool, 16, context.temp_allocator)
	add :: proc(out: ^[dynamic]u32, seen: ^map[u32]bool, vi: u32) {
		if int(vi) >= len(_mesh_ed.verts) || vi in seen do return
		seen[vi] = true
		append(out, vi)
	}
	switch _mesh_ed.select_mode {
	case .Vertex:
		for vi in _mesh_ed.selected_verts do add(out, &seen, vi)
	case .Edge:
		if _mesh_ed.has_selected_edge {
			add(out, &seen, _mesh_ed.selected_edge[0])
			add(out, &seen, _mesh_ed.selected_edge[1])
		}
	case .Face:
		if _mesh_ed.selected_face >= 0 && _mesh_ed.selected_face < len(_mesh_ed.faces) {
			for vi in _mesh_ed.faces[_mesh_ed.selected_face].verts do add(out, &seen, vi)
		}
		for fi in _mesh_ed.sel_faces {
			if fi >= 0 && fi < len(_mesh_ed.faces) {
				for vi in _mesh_ed.faces[fi].verts do add(out, &seen, vi)
			}
		}
	case .Object:
	}
}

// Returns true when the mouse is over or dragging/resizing the CAD Rail / Drawer in Scene3D
// so viewport click-to-pick does not click through the drawer UI.
left_drawer_wants_mouse :: proc() -> bool {
	return _mesh_ed.drawer_hovered || _mesh_ed.dragging_rail || _mesh_ed.resizing_drawer
}

// Returns the active floating CAD Rail + Drawer screen rectangle so `dock.odin` can
// indent or wrap `.Top_Left` / `.Bottom_Left` Scene3D overlay rows cleanly around it.
get_cad_floating_obstruction_rect :: proc() -> (rmin, rmax: im.Vec2, active: bool) {
	if !_mesh_ed.obstruct_active || hooks.rig_get_viewport_mode() != .CAD_Blockout {
		return {}, {}, false
	}
	side := CAD_Dock_Side(clamp(cad_csg.csg_settings.cad_dock_side, 0, 2))
	if side != .Floating && !_mesh_ed.dragging_rail {
		return {}, {}, false
	}
	return _mesh_ed.obstruct_min, _mesh_ed.obstruct_max, true
}

// Pure, headless-testable layout solver for the CAD Icon Rail + Popover Drawer:
//   - `.Left`: docks below all wrapped `.Top_Left` / `.Left` Scene3D overlays; drawer opens rightward.
//   - `.Right`: docks below `.Top_Right` / `.Right` overlays; drawer flips cleanly leftward.
//   - `.Floating`: clamps normalized `[0..1]` coordinates inside `Scene3D` and auto-flips the
//     drawer leftward when near the right viewport border so it never clips off-screen.
compute_cad_drawer_layout :: proc(
	img_min, img_max: im.Vec2,
	left_top_offset, right_top_offset: f32,
	dock_side: CAD_Dock_Side,
	float_norm: [2]f32,
	rail_w, rail_h: f32,
	cur_drawer_w, desired_drawer_h: f32,
) -> (res: CAD_Drawer_Layout) {
	margin    :: f32(6.0)
	gap       :: f32(6.0)
	bot_hud_h :: f32(38.0)

	bot_limit := max(img_max.y - bot_hud_h, img_min.y + 120.0)

	switch dock_side {
	case .Left:
		top_y := math.round(img_min.y + max(42.0, left_top_offset + 12.0))
		avail_h := max(bot_limit - top_y, 120.0)
		rh := min(rail_h, avail_h)
		dh := min(desired_drawer_h, avail_h)

		res.rail_min = {math.round(img_min.x + margin), top_y}
		res.rail_max = {res.rail_min.x + rail_w, top_y + rh}
		res.drawer_opens_left = false

		d_x0 := res.rail_max.x + gap
		d_x1 := min(d_x0 + cur_drawer_w, max(img_max.x - margin, d_x0))
		res.drawer_min = {d_x0, top_y}
		res.drawer_max = {d_x1, top_y + dh}

	case .Right:
		top_y := math.round(img_min.y + max(42.0, right_top_offset + 12.0))
		avail_h := max(bot_limit - top_y, 120.0)
		rh := min(rail_h, avail_h)
		dh := min(desired_drawer_h, avail_h)

		r_x1 := math.round(max(img_max.x - margin, img_min.x + margin + rail_w))
		res.rail_min = {r_x1 - rail_w, top_y}
		res.rail_max = {r_x1, top_y + rh}
		res.drawer_opens_left = true

		d_x1 := res.rail_min.x - gap
		d_x0 := max(d_x1 - cur_drawer_w, min(img_min.x + margin, d_x1))
		res.drawer_min = {d_x0, top_y}
		res.drawer_max = {d_x1, top_y + dh}

	case .Floating:
		max_avail_h := max(bot_limit - (img_min.y + margin), 120.0)
		rh := min(rail_h, max_avail_h)
		span_x := max((img_max.x - margin) - (img_min.x + margin) - rail_w, 0.0)
		span_y := max(bot_limit - (img_min.y + margin) - rh, 0.0)

		rx := math.round(img_min.x + margin + clamp(float_norm.x, 0.0, 1.0) * span_x)
		ry := math.round(img_min.y + margin + clamp(float_norm.y, 0.0, 1.0) * span_y)
		res.rail_min = {rx, ry}
		res.rail_max = {rx + rail_w, ry + rh}

		dh := min(desired_drawer_h, max(bot_limit - ry, 120.0))
		room_right := (img_max.x - margin) - (res.rail_max.x + gap)
		room_left  := (res.rail_min.x - gap) - (img_min.x + margin)
		if cur_drawer_w > 0 && room_right < cur_drawer_w && room_left > room_right {
			res.drawer_opens_left = true
			d_x1 := res.rail_min.x - gap
			d_x0 := max(d_x1 - cur_drawer_w, min(img_min.x + margin, d_x1))
			res.drawer_min = {d_x0, ry}
			res.drawer_max = {d_x1, ry + dh}
		} else {
			res.drawer_opens_left = false
			d_x0 := res.rail_max.x + gap
			d_x1 := min(d_x0 + cur_drawer_w, max(img_max.x - margin, d_x0))
			res.drawer_min = {d_x0, ry}
			res.drawer_max = {d_x1, ry + dh}
		}
	}

	if cur_drawer_w >= 8.0 {
		res.obstruct_min = {min(res.rail_min.x, res.drawer_min.x), min(res.rail_min.y, res.drawer_min.y)}
		res.obstruct_max = {max(res.rail_max.x, res.drawer_max.x), max(res.rail_max.y, res.drawer_max.y)}
	} else {
		res.obstruct_min = res.rail_min
		res.obstruct_max = res.rail_max
	}
	return res
}

// Returns true when Scene3D is currently in `CAD_Blockout` viewport mode.
is_in_cad_mode :: proc() -> bool {
	_sync_viewport_mode()
	return hooks.rig_get_viewport_mode() == .CAD_Blockout
}

// Keybinding query helpers backed by `cad_csg.csg_settings` (configurable in Project Settings & CAD Panel)
are_cad_hotkeys_enabled :: proc() -> bool {
	return cad_csg.csg_settings.enable_all_keybindings
}

are_transform_tool_hotkeys_enabled :: proc() -> bool {
	return cad_csg.csg_settings.enable_all_keybindings && cad_csg.csg_settings.enable_transform_tool_hotkeys
}

are_subtool_number_hotkeys_enabled :: proc() -> bool {
	return cad_csg.csg_settings.enable_all_keybindings && cad_csg.csg_settings.enable_subtool_number_hotkeys
}

are_axis_lock_hotkeys_enabled :: proc() -> bool {
	return cad_csg.csg_settings.enable_all_keybindings && cad_csg.csg_settings.enable_axis_lock_hotkeys
}

are_modeling_op_hotkeys_enabled :: proc() -> bool {
	return cad_csg.csg_settings.enable_all_keybindings && cad_csg.csg_settings.enable_modeling_op_hotkeys
}


active_workspace_tab :: proc() -> CAD_Workspace_Tab {
	_ensure_mesh_ed_init()
	return _mesh_ed.workspace_tab
}

set_workspace_tab :: proc(tab: CAD_Workspace_Tab) {
	_ensure_mesh_ed_init()
	_mesh_ed.workspace_tab = tab
	hooks.rig_set_viewport_mode(.CAD_Blockout)
	_ed.prev_viewport_mode = .CAD_Blockout
	if tab == .Mesh_Editor {
		// In Mesh Editor mode, disable CSG drawing sub-tool so sub-object mesh gizmos own the viewport
		_ed.tool_active = false
		_sync_mesh_editor_with_selection()
	}
}

active_axis_constraint :: proc() -> Axis_Constraint {
	_ensure_mesh_ed_init()
	return _mesh_ed.axis_lock
}

set_axis_constraint :: proc(axis: Axis_Constraint) {
	_ensure_mesh_ed_init()
	if _mesh_ed.axis_lock == axis {
		_mesh_ed.axis_lock = .Free
	} else {
		_mesh_ed.axis_lock = axis
	}
}
