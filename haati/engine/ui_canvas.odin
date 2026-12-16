package engine

// The canvas tree: the layout half of UI (docs/Gui.md). RectTransform lays a
// node out inside its parent's rect, Canvas roots a tree on the game
// viewport, CanvasScaler sets how many screen pixels a canvas unit is, and
// CanvasRenderer marks a node as drawing. What a node draws is a graphic
// component (Image in packages/mhgui, Text in packages/text) embedding
// `Graphic` and registered through canvas_graphic_register; the one canvas
// collector here walks the tree and asks each graphic for its quads. Layout
// containers plug in through canvas_layout_register.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "haati:engine/input"

// A rectangle in canvas units: bottom-left origin, y up, the same
// orientation as NDC.
Rect :: struct {
	pos:  [2]f32, // bottom-left corner
	size: [2]f32,
}

// --- RectTransform ----------------------------------------------------------------------

// Lays the node out inside the PARENT rect: the anchors pick a sub-rect of
// it, size_delta grows that sub-rect, and the pivot lands on the anchor
// reference point plus anchored_position. The node's Transform position
// takes no part; rotation and scale apply around the pivot.
@(component={menu="UI/RectTransform"})
@(typ_guid={guid = "36e133bb-7979-48ba-8b1b-57385558f37d"})
RectTransform :: struct {
	using base:        CompData,
	anchor_min:        [2]f32, // parent-relative 0..1, bottom-left anchor
	anchor_max:        [2]f32, // parent-relative 0..1, top-right anchor
	pivot:             [2]f32, // 0..1 inside the node's own rect
	anchored_position: [3]f32, // pivot offset from the anchor reference point, canvas units; z is depth off the canvas plane (Unity's anchoredPosition3D)
	size_delta:        [2]f32, // size added to the anchor span (or margins when stretched), canvas units
	z_index:           i32,    // explicit integer Z-order for 2D/UI draw & hit sorting (higher draws over lower without Z-axis camera movement)
}

reset_RectTransform :: proc(rt: ^RectTransform) {
	rt.anchor_min = {0.5, 0.5}
	rt.anchor_max = {0.5, 0.5}
	rt.pivot = {0.5, 0.5}
	rt.size_delta = {100, 100}
	rt.z_index = 0
}

// Standard 16-cell UMG / Godot 2D anchor presets.
UI_Anchor_Preset :: enum u8 {
	Top_Left,
	Top_Center,
	Top_Right,
	Top_Stretch,
	Middle_Left,
	Center,
	Middle_Right,
	Middle_Stretch,
	Bottom_Left,
	Bottom_Center,
	Bottom_Right,
	Bottom_Stretch,
	Left_Stretch,
	Center_Stretch,
	Right_Stretch,
	Full_Stretch,
}

// Apply a UMG/Godot anchor preset to `rt` (setting min/max anchors, pivot, and
// margins/size_delta so the element scales with window resizing).
// When `keep_rect` is true (default), `anchored_position` and `size_delta` are
// recalculated for the new anchor location so the widget's visual position and
// size on the canvas remain unchanged.
rect_transform_apply_preset :: proc(rt: ^RectTransform, parent: Rect, preset: UI_Anchor_Preset, keep_rect := true) {
	if rt == nil do return
	prev_rect := rect_resolve(parent, rt)
	amin, amax, piv: [2]f32
	switch preset {
	case .Top_Left:       amin = {0.0, 1.0}; amax = {0.0, 1.0}; piv = {0.0, 1.0}
	case .Top_Center:     amin = {0.5, 1.0}; amax = {0.5, 1.0}; piv = {0.5, 1.0}
	case .Top_Right:      amin = {1.0, 1.0}; amax = {1.0, 1.0}; piv = {1.0, 1.0}
	case .Top_Stretch:    amin = {0.0, 1.0}; amax = {1.0, 1.0}; piv = {0.5, 1.0}
	case .Middle_Left:    amin = {0.0, 0.5}; amax = {0.0, 0.5}; piv = {0.0, 0.5}
	case .Center:         amin = {0.5, 0.5}; amax = {0.5, 0.5}; piv = {0.5, 0.5}
	case .Middle_Right:   amin = {1.0, 0.5}; amax = {1.0, 0.5}; piv = {1.0, 0.5}
	case .Middle_Stretch: amin = {0.0, 0.5}; amax = {1.0, 0.5}; piv = {0.5, 0.5}
	case .Bottom_Left:    amin = {0.0, 0.0}; amax = {0.0, 0.0}; piv = {0.0, 0.0}
	case .Bottom_Center:  amin = {0.5, 0.0}; amax = {0.5, 0.0}; piv = {0.5, 0.0}
	case .Bottom_Right:   amin = {1.0, 0.0}; amax = {1.0, 0.0}; piv = {1.0, 0.0}
	case .Bottom_Stretch: amin = {0.0, 0.0}; amax = {1.0, 0.0}; piv = {0.5, 0.0}
	case .Left_Stretch:   amin = {0.0, 0.0}; amax = {0.0, 1.0}; piv = {0.0, 0.5}
	case .Center_Stretch: amin = {0.5, 0.0}; amax = {0.5, 1.0}; piv = {0.5, 0.5}
	case .Right_Stretch:  amin = {1.0, 0.0}; amax = {1.0, 1.0}; piv = {1.0, 0.5}
	case .Full_Stretch:   amin = {0.0, 0.0}; amax = {1.0, 1.0}; piv = {0.5, 0.5}
	}
	rt.anchor_min = amin
	rt.anchor_max = amax
	rt.pivot = piv
	if keep_rect {
		rect_transform_keep_rect(rt, parent, prev_rect)
	} else {
		rt.anchored_position.xy = {0, 0}
		rt.size_delta.x = 0 if amin.x != amax.x else prev_rect.size.x
		rt.size_delta.y = 0 if amin.y != amax.y else prev_rect.size.y
	}
}

// Returns explicit (left, bottom, right, top) margins relative to the anchor box.
rect_transform_get_margins :: proc(rt: ^RectTransform) -> (left, bottom, right, top: f32) {
	if rt == nil do return
	off_min := rt.anchored_position.xy - rt.size_delta * rt.pivot
	off_max := rt.anchored_position.xy + rt.size_delta * (1 - rt.pivot)
	return off_min.x, off_min.y, -off_max.x, -off_max.y
}

// Sets explicit (left, bottom, right, top) margins relative to the anchor box.
rect_transform_set_margins :: proc(rt: ^RectTransform, left, bottom, right, top: f32) {
	if rt == nil do return
	off_min := [2]f32{left, bottom}
	off_max := [2]f32{-right, -top}
	size := off_max - off_min
	rt.size_delta = size
	rt.anchored_position.xy = off_min + size * rt.pivot
}

// The rect math. With both anchors equal the node has a fixed size
// (size_delta) at a point; with anchors apart it stretches with the parent
// and size_delta is the margin (negative shrinks).
rect_resolve :: proc(parent: Rect, rt: ^RectTransform) -> Rect {
	lo := parent.pos + parent.size * rt.anchor_min
	hi := parent.pos + parent.size * rt.anchor_max
	size := (hi - lo) + rt.size_delta
	pivot_pos := lo + (hi - lo) * rt.pivot + rt.anchored_position.xy
	return Rect{pos = pivot_pos - size * rt.pivot, size = size}
}

// --- Canvas -----------------------------------------------------------------------------

// Where a canvas lives (see canvas_placement):
// - ScreenSpaceOverlay (ViewportHUD): Flat screen-space overlay with anchor/margin positioning.
// - ScreenSpaceCamera: A plane plane_distance in front of render_camera, drawn with depth.
// - WorldSpace: Rendered as an actual 3D planar surface within the 3D scene hierarchy.
// - ScreenSpace3DTracked: Rendered in screen space on top, with its 2D position calculated
//   from an unprojected 3D world transform (tracked_target + tracked_world_offset).
Canvas_Render_Mode :: enum u8 {
	ScreenSpaceOverlay,   // ViewportHUD: the game viewport in canvas units, drawn over everything
	ScreenSpaceCamera,    // a plane plane_distance in front of render_camera, drawn by that camera with depth
	WorldSpace,           // a 3D world planar surface: RectTransform gives size, Transform places it in 3D
	ScreenSpace3DTracked, // rendered flat in screen space on top, positioned at the projected 2D coordinates of a 3D world transform
}

// Canonical aliases for the three core projection modes:
CANVAS_MODE_VIEWPORT_HUD            :: Canvas_Render_Mode.ScreenSpaceOverlay
CANVAS_MODE_SCREEN_SPACE_3D_TRACKED :: Canvas_Render_Mode.ScreenSpace3DTracked
CANVAS_MODE_WORLD_SPACE             :: Canvas_Render_Mode.WorldSpace

// The root of a UI tree (and wrapper component allowing a Scene3D to import Scene2D instances).
// Canvases stack by sort_order; nodes inside a canvas sort by RectTransform.z_index.
@(component={menu="UI/Canvas"})
@(typ_guid={guid = "ba2db3cd-79be-4d26-9cab-be3fc317d685"})
Canvas :: struct {
	using base:            CompData,
	render_mode:           Canvas_Render_Mode,
	sort_order:            i32, // higher draws over lower canvases
	render_camera:         Ref_Local `ref:"Transform"`, // ScreenSpaceCamera: the camera node; empty falls back to overlay
	plane_distance:        f32, // ScreenSpaceCamera: how far in front of the camera the canvas plane sits
	tracked_target:        Ref_Local `ref:"Transform"`, // ScreenSpace3DTracked: 3D world transform to track (empty = canvas.owner)
	tracked_world_offset:  [3]f32, // ScreenSpace3DTracked: 3D world-space offset added before projecting to 2D screen space
	tracked_screen_offset: [2]f32, // ScreenSpace3DTracked: 2D canvas-unit offset added after projecting to screen space
	scene_2d_asset:        Asset_GUID `ext:"scene"`, // Optional Scene2D (.scene) asset imported by this Canvas wrapper
}

reset_Canvas :: proc(c: ^Canvas) {
	c.plane_distance = 100
}

// Imports/instantiates a Scene2D (.scene) asset under `canvas_tH` so a Scene3D
// can embed reusable 2D/UI scenes via its Canvas wrapper component.
canvas_import_scene_2d :: proc(canvas_tH: Transform_Handle, scene_guid: Asset_GUID = {}) -> (inst_tH: Transform_Handle, ok: bool) {
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(canvas_tH)) do return {}, false
	_, canvas := transform_get_comp(canvas_tH, Canvas)
	guid := scene_guid
	if asset_guid_is_empty(guid) && canvas != nil {
		guid = canvas.scene_2d_asset
	}
	if asset_guid_is_empty(guid) do return {}, false
	if canvas != nil do canvas.scene_2d_asset = guid
	ct := pool_get(&w.transforms, Handle(canvas_tH))
	if ct == nil || ct.scene == nil do return {}, false
	inst_tH = scene_instantiate_guid_nested(guid, canvas_tH)
	return inst_tH, inst_tH != {}
}

// Calculates the 2D canvas-unit translation offset for a `ScreenSpace3DTracked` canvas
// by projecting its tracked 3D world transform (`tracked_target` + `tracked_world_offset`)
// through `view.view_proj` into 2D screen space. Returns `visible = false` when behind camera.
canvas_tracked_screen_offset :: proc(canvas: ^Canvas, view: Render_View, root: Rect, scale: f32) -> (offset: [2]f32, visible: bool) {
	if canvas == nil do return {}, false
	target_tH := Transform_Handle(canvas.tracked_target.handle)
	w := ctx_world()
	if target_tH == {} || w == nil || !pool_valid(&w.transforms, Handle(target_tH)) {
		target_tH = canvas.owner
	}
	if w == nil || !pool_valid(&w.transforms, Handle(target_tH)) do return {}, false
	world_pos := transform_world(target_tH).position + canvas.tracked_world_offset
	clip := view.view_proj * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}
	if clip.w <= 0.0001 do return {}, false
	ndc_x := clip.x / clip.w
	ndc_y := clip.y / clip.w
	screen_px := [2]f32{(ndc_x * 0.5 + 0.5) * view.width, (ndc_y * 0.5 + 0.5) * view.height}
	canvas_pt := screen_px / max(scale, 0.0001) + canvas.tracked_screen_offset
	// Shift the canvas root center (`root.size * 0.5`) to `canvas_pt` so UI elements
	// anchored to Center (0.5, 0.5) appear centered directly on the projected 3D point.
	return canvas_pt - root.size * 0.5, true
}

// Makes a canvas receive pointer events: the pointer pass (canvas_raycast)
// only looks at canvases carrying one. GameObject > UI > Canvas adds it.
@(component={menu="UI/GraphicRaycaster"})
@(typ_guid={guid = "b625f6b5-e1fd-4590-9757-ffa073e23bef"})
GraphicRaycaster :: struct {
	using base:               CompData,
	ignore_reversed_graphics: bool, // a graphic whose rect faces away from the viewer (flipped by a transform) is not hit
}

reset_GraphicRaycaster :: proc(r: ^GraphicRaycaster) {
	r.ignore_reversed_graphics = true
}

// Marks a node as drawing. What it draws comes from the node's graphic
// (packages/mhgui Image); a CanvasRenderer without one draws nothing.
// Disabling it hides the node's graphic without touching the graphic's
// settings.
@(component={menu="UI/CanvasRenderer"})
@(typ_guid={guid = "56334c3e-5a5d-4a74-981f-3682e7c9dc9a"})
CanvasRenderer :: struct {
	using base: CompData,
	// A runtime tint over the graphic's color (Unity's CanvasRenderer.SetColor):
	// what a Selectable's transition writes. Never saved; `tinted` says the
	// tint is set, so a loaded (zeroed) renderer draws untinted.
	tint:   [4]f32 `json:"-" inspect:"-"`,
	tinted: bool   `json:"-" inspect:"-"`,
}

canvas_renderer_set_tint :: proc(cr: ^CanvasRenderer, tint: [4]f32) {
	cr.tint = tint
	cr.tinted = true
}

reset_CanvasRenderer :: proc(cr: ^CanvasRenderer) {
}

// --- CanvasScaler -----------------------------------------------------------------------

// How the canvas resolution follows the screen. Sits on the Canvas node.
Scale_Mode :: enum u8 {
	Constant_Pixel_Size,    // one canvas unit is scale_factor screen pixels
	Scale_With_Screen_Size, // the canvas is reference_resolution units wide/tall, scaled to fit the screen
}

// Scales the canvas as a whole so a layout authored once holds up across
// window sizes. Without a CanvasScaler one canvas unit is one screen pixel.
@(component={menu="UI/CanvasScaler"})
@(typ_guid={guid = "39805feb-6d86-481c-bb1a-f662b7309f64"})
CanvasScaler :: struct {
	using base:           CompData,
	mode:                 Scale_Mode,
	scale_factor:         f32,    // Constant_Pixel_Size
	reference_resolution: [2]f32, // Scale_With_Screen_Size: the authored canvas size
	// Scale_With_Screen_Size: 0 fits the reference width, 1 the reference
	// height, values between blend the two (logarithmically, so 0.5 is the
	// geometric mean).
	match:                f32,
}

reset_CanvasScaler :: proc(cs: ^CanvasScaler) {
	cs.mode = .Scale_With_Screen_Size
	cs.scale_factor = 1
	cs.reference_resolution = {1920, 1080}
	cs.match = 0.5
}

// Screen pixels per canvas unit for `screen`.
scaler_factor :: proc(cs: ^CanvasScaler, screen: [2]f32) -> f32 {
	switch cs.mode {
	case .Constant_Pixel_Size:
		return max(cs.scale_factor, 0.0001)
	case .Scale_With_Screen_Size:
		ref := cs.reference_resolution
		if ref.x <= 0 || ref.y <= 0 || screen.x <= 0 || screen.y <= 0 do return 1
		log_w := math.log2(screen.x / ref.x)
		log_h := math.log2(screen.y / ref.y)
		m := clamp(cs.match, 0, 1)
		return math.pow(f32(2), log_w * (1 - m) + log_h * m)
	}
	return 1
}

// The canvas node's scale for `screen`: its CanvasScaler's, or 1.
canvas_scale :: proc(canvas_tH: Transform_Handle, screen: [2]f32) -> f32 {
	if _, cs := transform_get_comp(canvas_tH, CanvasScaler); cs != nil && cs.enabled {
		return scaler_factor(cs, screen)
	}
	return 1
}

// --- Canvas space -------------------------------------------------------------------------

// The game viewport in pixels as last rendered (render_world_cameras), the
// size every canvas measures itself against outside a Game view: the scene
// view, the rect tool, position conversion. 1920x1080 until a frame rendered.
@(private = "file") _canvas_game_viewport: [2]f32 = {1920, 1080}
@(private = "file") _canvas_scene_2d_override: bool
@(private = "file") _canvas_suppress_overlay_in_scene_3d: bool
@(private = "file") _canvas_scene_2d_size: [2]f32 = {1920, 1080}
@(private = "file") _canvas_scene_2d_target_canvas: Transform_Handle

canvas_set_game_viewport :: proc(size: [2]f32) {
	if size.x > 0 && size.y > 0 do _canvas_game_viewport = size
}

canvas_game_viewport :: proc() -> [2]f32 {
	if _canvas_scene_2d_override do return _canvas_scene_2d_size
	return _canvas_game_viewport
}

// Synchronizes the active Scene 2D reference resolution with the canvas layout
// engine so offscreen Scene 2D rendering, anchor presets, and the RectTransform
// Inspector resolve against the exact same 2D canvas dimensions.
// When `target_canvas != {}`, `canvas_collect_graphics` in Scene 2D mode isolates
// and renders only that specific Canvas.
canvas_set_scene_2d_viewport :: proc(size: [2]f32, override := false, target_canvas: Transform_Handle = {}) {
	if size.x > 0 && size.y > 0 {
		_canvas_scene_2d_size = size
	}
	_canvas_scene_2d_override = override
	_canvas_scene_2d_target_canvas = target_canvas
}

canvas_set_suppress_overlay_in_scene_3d :: proc(suppress: bool) {
	_canvas_suppress_overlay_in_scene_3d = suppress
}

canvas_suppress_overlay_in_scene_3d :: proc() -> bool {
	return _canvas_suppress_overlay_in_scene_3d
}

// The canvas rect for a Game view: the viewport in canvas units.
canvas_rect :: proc(view: Render_View, canvas_tH: Transform_Handle) -> Rect {
	screen := [2]f32{view.width, view.height}
	return Rect{pos = {0, 0}, size = screen / canvas_scale(canvas_tH, screen)}
}

// The canvas in WORLD space (the scene view): a rect with its bottom-left at
// the origin in the XY plane, one world unit per canvas unit, sized like the
// game viewport over the canvas scale. Editor tools work in this space.
canvas_world_rect :: proc(canvas_tH: Transform_Handle) -> Rect {
	if _canvas_scene_2d_override {
		return Rect{pos = {0, 0}, size = _canvas_scene_2d_size}
	}
	vp := _canvas_game_viewport
	return Rect{pos = {0, 0}, size = vp / canvas_scale(canvas_tH, vp)}
}

// Where a canvas sits: its root rect in canvas units and the matrix taking
// canvas space to world. `screen` is the viewport the canvas measures against
// (a Game view's size, else canvas_game_viewport).
//
// - Overlay: the viewport rect at the world origin, identity. `in_world` is
//   false: a Game view maps it onto its pixels instead (canvas_view_corners).
// - ScreenSpaceCamera: the viewport rect, placed plane_distance in front of
//   the camera, facing it, scaled so its height spans the camera's view there
//   (2 d tan(fov/2)). Without a resolvable camera it behaves as Overlay.
// - WorldSpace: the node's RectTransform size around its pivot, through the
//   node's world transform.
canvas_placement :: proc(canvas_tH: Transform_Handle, screen: [2]f32) -> (root: Rect, xform: matrix[4, 4]f32, in_world: bool) {
	if _canvas_scene_2d_override {
		return Rect{pos = {0, 0}, size = _canvas_scene_2d_size}, linalg.MATRIX4F32_IDENTITY, false
	}
	_, canvas := transform_get_comp(canvas_tH, Canvas)
	root = Rect{pos = {0, 0}, size = screen / canvas_scale(canvas_tH, screen)}
	xform = linalg.MATRIX4F32_IDENTITY
	if canvas == nil do return
	switch canvas.render_mode {
	case .ScreenSpaceOverlay, .ScreenSpace3DTracked:
	case .ScreenSpaceCamera:
		cam_tH := Transform_Handle(canvas.render_camera.handle)
		_, cam := transform_get_comp(cam_tH, Camera)
		if cam == nil do return
		tw := transform_world(cam_tH)
		rot := quat_to_matrix3(tw.rotation)
		forward := [3]f32{-rot[0, 2], -rot[1, 2], -rot[2, 2]}
		d := max(canvas.plane_distance, cam.near_clip)
		height := 2 * d * math.tan(math.to_radians(cam.fov) * 0.5)
		k := height / max(root.size.y, 1)
		center := tw.position + forward * d
		xform = trs_matrix(center, tw.rotation, {k, k, k}) * linalg.matrix4_translate_f32({-root.size.x * 0.5, -root.size.y * 0.5, 0})
		in_world = true
	case .WorldSpace:
		size := [2]f32{100, 100}
		pivot := [2]f32{0.5, 0.5}
		if _, rt := transform_get_comp(canvas_tH, RectTransform); rt != nil {
			size = rt.size_delta
			pivot = rt.pivot
		}
		root = Rect{pos = -size * pivot, size = size}
		tw := transform_world(canvas_tH)
		xform = trs_matrix(tw.position, tw.rotation, tw.scale)
		in_world = true
	}
	return
}

// anchored_position and size_delta that resolve to `rect` under the current
// anchors and pivot: what keeps a rect in place while its anchors or pivot
// change (the inspector and the rect tool, Unity's non-raw editing).
rect_transform_keep_rect :: proc(rt: ^RectTransform, parent, rect: Rect) {
	lo := parent.pos + parent.size * rt.anchor_min
	hi := parent.pos + parent.size * rt.anchor_max
	rt.size_delta = rect.size - (hi - lo)
	pivot_pos := rect.pos + rect.size * rt.pivot
	rt.anchored_position.xy = pivot_pos - (lo + (hi - lo) * rt.pivot)
}

// Whether a layout provider (a LayoutGroup) owns the node's rect: its
// anchored position and size are not its own then.
rect_transform_driven :: proc(tH: Transform_Handle) -> bool {
	canvas := canvas_of(tH)
	if canvas == (Transform_Handle{}) || canvas == tH do return false
	nodes := make([dynamic]Node_Rect, context.temp_allocator)
	canvas_resolve_rects(canvas, canvas_world_rect(canvas), &nodes)
	for n in nodes do if n.tH == tH do return n.driven
	return false
}

// The canvas's nodes with WORLD transforms (canvas_placement applied), for
// gizmos, picking and framing in the scene view. Returns the placement too.
canvas_resolve_placed :: proc(canvas_tH: Transform_Handle, out: ^[dynamic]Node_Rect) -> (root: Rect, xform: matrix[4, 4]f32) {
	root, xform, _ = canvas_placement(canvas_tH, _canvas_game_viewport)
	canvas_resolve_rects(canvas_tH, root, out)
	for &n in out do n.xform = xform * n.xform
	return
}

// z01 NDC depth of the canvas plane in a Game view: just inside the near
// plane (0), so nothing in the scene passes the depth test in front of it.
CANVAS_NDC_Z :: f32(0.0005)

// The world-space quad screen-pixel corners cover in a Game view: each
// unprojected onto the canvas plane, so the quad lands on exactly those
// pixels whatever the camera does. Screen y is up, like canvas space.
canvas_view_corners :: proc(view: Render_View, screen: [4][2]f32) -> [4][3]f32 {
	to_world :: proc(view: Render_View, p: [2]f32) -> [3]f32 {
		ndc_x := 2 * p.x / max(view.width, 1) - 1
		ndc_y := 2 * p.y / max(view.height, 1) - 1
		h := view.inv_view_proj * [4]f32{ndc_x, ndc_y, CANVAS_NDC_Z, 1}
		return h.xyz / h.w
	}
	return {to_world(view, screen[0]), to_world(view, screen[1]), to_world(view, screen[2]), to_world(view, screen[3])}
}

// World corners of a canvas rect: bl, br, tr, tl at z = 0.
canvas_world_corners :: proc(r: Rect) -> [4][3]f32 {
	x0, y0 := r.pos.x, r.pos.y
	x1, y1 := x0 + r.size.x, y0 + r.size.y
	return {{x0, y0, 0}, {x1, y0, 0}, {x1, y1, 0}, {x0, y1, 0}}
}

// --- Rect walk ------------------------------------------------------------------------------

// One resolved node, in draw order (parents before children, siblings in
// hierarchy order — refined by explicit integer `z_index`). `rect` is the
// node's rect in its PARENT's unrotated space; `xform` maps that space, and
// the space the node's own children resolve in, to canvas space.
Node_Rect :: struct {
	tH:              Transform_Handle,
	rect:            Rect,
	xform:           matrix[4, 4]f32,
	driven:          bool, // the rect came from a layout provider, not the node's own anchors and size
	z_index:         i32,  // accumulated explicit integer Z-order for 2D/UI sorting
	alpha:           f32,  // accumulated CanvasGroup alpha multiplier (0..1)
	interactable:    bool, // accumulated CanvasGroup interactable flag
	blocks_raycasts: bool, // accumulated CanvasGroup blocks_raycasts flag
	has_clip:        bool, // true when inside one or more RectMask2D clip bounds
	clip_rect:       Rect, // intersected canvas-space clip rect
}

// The transform that lifts a node `depth` off the canvas plane and rotates
// by `rotation` and scales by `scale` around `pivot` (a canvas point on the
// plane).
rect_affine :: proc(pivot: [2]f32, depth: f32, rotation: [4]f32, scale: [3]f32) -> matrix[4, 4]f32 {
	p := [3]f32{pivot.x, pivot.y, 0}
	return trs_matrix({p.x, p.y, depth}, _quat_safe(rotation), scale) * linalg.matrix4_translate_f32(-p)
}

// A canvas point through a node transform: the 3D point it lands on.
rect_apply :: proc(m: matrix[4, 4]f32, p: [2]f32) -> [3]f32 {
	r := m * [4]f32{p.x, p.y, 0, 1}
	return r.xyz
}

// A canvas direction through a node transform (no translation), projected
// back onto the plane.
rect_apply_dir :: proc(m: matrix[4, 4]f32, v: [2]f32) -> [2]f32 {
	r := m * [4]f32{v.x, v.y, 0, 0}
	return r.xy
}

// The corners of `r` (bl, br, tr, tl) through `m`: 3D canvas-space points,
// on the plane unless the chain tilts them.
rect_corners :: proc(r: Rect, m: matrix[4, 4]f32) -> [4][3]f32 {
	x0, y0 := r.pos.x, r.pos.y
	x1, y1 := x0 + r.size.x, y0 + r.size.y
	return {rect_apply(m, {x0, y0}), rect_apply(m, {x1, y0}), rect_apply(m, {x1, y1}), rect_apply(m, {x0, y1})}
}

// A layout container (packages/mhgui LayoutGroup): asked for every node in
// the walk with the node's rect and its active RectTransform children in
// order. A provider that lays the node out fills `out` (one rect per child)
// and returns true; otherwise the children resolve from their own anchors.
Canvas_Layout_Provider :: proc(tH: Transform_Handle, rect: Rect, children: []Transform_Handle, out: []Rect) -> bool

_canvas_layout_providers: [dynamic]Canvas_Layout_Provider

// Process-global registry: never borrows the caller's allocator.
canvas_layout_register :: proc(p: Canvas_Layout_Provider) {
	context.allocator = runtime.default_allocator()
	if _canvas_layout_providers == nil do _canvas_layout_providers = make([dynamic]Canvas_Layout_Provider)
	append(&_canvas_layout_providers, p)
}

// Per-node clip / group cascade hook (packages/mhgui RectMask2D & CanvasGroup).
Canvas_Node_Modifier :: struct {
	has_clip:             bool,
	clip_rect:            Rect, // canvas-space clip rectangle
	has_group:            bool,
	alpha:                f32,
	interactable:         bool,
	blocks_raycasts:      bool,
	ignore_parent_groups: bool,
}

Canvas_Node_Modifier_Provider :: proc(tH: Transform_Handle, rect: Rect, xform: matrix[4, 4]f32) -> (mod: Canvas_Node_Modifier, ok: bool)

_canvas_node_modifiers: [dynamic]Canvas_Node_Modifier_Provider

canvas_node_modifier_register :: proc(p: Canvas_Node_Modifier_Provider) {
	if p == nil do return
	context.allocator = runtime.default_allocator()
	if _canvas_node_modifiers == nil do _canvas_node_modifiers = make([dynamic]Canvas_Node_Modifier_Provider)
	for existing in _canvas_node_modifiers {
		if existing == p do return
	}
	append(&_canvas_node_modifiers, p)
}

@(private = "file")
_rect_intersect :: proc(a, b: Rect) -> Rect {
	x0 := max(a.pos.x, b.pos.x)
	y0 := max(a.pos.y, b.pos.y)
	x1 := min(a.pos.x + a.size.x, b.pos.x + b.size.x)
	y1 := min(a.pos.y + a.size.y, b.pos.y + b.size.y)
	return Rect{
		pos  = {x0, y0},
		size = {max(x1 - x0, 0), max(y1 - y0, 0)},
	}
}

// Resolves the rect of the canvas node (always `root`, the canvas drives it)
// and of every active node under it, appended to `out` in draw order. A node
// without a RectTransform passes its parent's rect through, so plain grouping
// nodes cost nothing. A node a layout provider claims places its RectTransform
// children itself. Inactive nodes and their subtrees are skipped.
canvas_resolve_rects :: proc(canvas_tH: Transform_Handle, root: Rect, out: ^[dynamic]Node_Rect) {
	w := ctx_world()
	Entry :: struct {
		tH:              Transform_Handle,
		parent:          Rect,
		xform:           matrix[4, 4]f32, // the parent's space -> canvas space
		forced:          Rect, // the rect a layout assigned
		laid:            bool, // forced is set
		parent_z:        i32,
		alpha:           f32,
		interactable:    bool,
		blocks_raycasts: bool,
		has_clip:        bool,
		clip_rect:       Rect,
	}
	stack := make([dynamic]Entry, context.temp_allocator)
	append(&stack, Entry{
		tH              = canvas_tH,
		parent          = root,
		xform           = linalg.MATRIX4F32_IDENTITY,
		parent_z        = 0,
		alpha           = 1.0,
		interactable    = true,
		blocks_raycasts = true,
	})
	children := make([dynamic]Transform_Handle, context.temp_allocator)
	laid := make([dynamic]Rect, context.temp_allocator)
	for len(stack) > 0 {
		e := pop(&stack)
		t := pool_get(&w.transforms, Handle(e.tH))
		if t == nil || !t.is_active do continue
		rect := e.parent
		xform := e.xform
		_, rt := transform_get_comp(e.tH, RectTransform)
		if rt != nil && !rt.enabled do rt = nil
		if e.laid {
			rect = e.forced
		} else if e.tH != canvas_tH && rt != nil {
			rect = rect_resolve(e.parent, rt)
		}
		node_z := e.parent_z
		// The node's own rotation and scale, around its pivot, in the parent's
		// space. The canvas node itself never rotates (overlay).
		if rt != nil && e.tH != canvas_tH {
			node_z += rt.z_index
			rot := _quat_safe(t.rotation)
			if rot != QUAT_IDENTITY || t.scale != {1, 1, 1} || rt.anchored_position.z != 0 {
				xform = e.xform * rect_affine(rect.pos + rect.size * rt.pivot, rt.anchored_position.z, rot, t.scale)
			}
		}

		alpha := e.alpha
		interactable := e.interactable
		blocks_raycasts := e.blocks_raycasts
		has_clip := e.has_clip
		clip_rect := e.clip_rect
		for mod_fn in _canvas_node_modifiers {
			if mod, ok := mod_fn(e.tH, rect, xform); ok {
				if mod.has_group {
					if mod.ignore_parent_groups {
						alpha = 1.0
						interactable = true
						blocks_raycasts = true
					}
					alpha = clamp(alpha * clamp(mod.alpha, 0.0, 1.0), 0.0, 1.0)
					interactable = interactable && mod.interactable
					blocks_raycasts = blocks_raycasts && mod.blocks_raycasts
				}
				if mod.has_clip {
					if has_clip {
						clip_rect = _rect_intersect(clip_rect, mod.clip_rect)
					} else {
						has_clip = true
						clip_rect = mod.clip_rect
					}
				}
			}
		}

		append(out, Node_Rect{
			tH              = e.tH,
			rect            = rect,
			xform           = xform,
			driven          = e.laid,
			z_index         = node_z,
			alpha           = alpha,
			interactable    = interactable,
			blocks_raycasts = blocks_raycasts,
			has_clip        = has_clip,
			clip_rect       = clip_rect,
		})

		// A layout container arranges the active RectTransform children; the
		// rest pass the rect through as usual.
		clear(&children)
		for child in t.children {
			ch := Transform_Handle(child.handle)
			ct := pool_get(&w.transforms, Handle(ch))
			if ct == nil || !ct.is_active do continue
			if _, rt := transform_get_comp(ch, RectTransform); rt != nil && rt.enabled do append(&children, ch)
		}
		has_layout := false
		if len(children) > 0 {
			resize(&laid, len(children))
			for p in _canvas_layout_providers {
				if p(e.tH, rect, children[:], laid[:]) {
					has_layout = true
					break
				}
			}
		}

		// Pushed in reverse so the pop order is hierarchy order; laid-out
		// children take their slot in the order they were listed.
		slot := len(children) - 1
		#reverse for child in t.children {
			ch := Transform_Handle(child.handle)
			entry := Entry{
				tH              = ch,
				parent          = rect,
				xform           = xform,
				parent_z        = node_z,
				alpha           = alpha,
				interactable    = interactable,
				blocks_raycasts = blocks_raycasts,
				has_clip        = has_clip,
				clip_rect       = clip_rect,
			}
			if slot >= 0 && children[slot] == ch {
				if has_layout {
					entry.forced = laid[slot]
					entry.laid = true
				}
				slot -= 1
			}
			append(&stack, entry)
		}
	}
}

// --- Position through the Transform API -----------------------------------------------------
//
// anchored_position is the stored value, the only one. The procs below are
// a second door into it: a set converts the given position into
// anchored_position, a read derives the position from it. Local positions
// are relative to the parent's pivot point, in the parent's space (its
// rotation and scale included), like localPosition under a RectTransform;
// z passes straight through as depth off the canvas plane. World positions
// are canvas-space points, the space the scene view shows.

// The canvas node above `tH`, or the zero handle.
canvas_of :: proc(tH: Transform_Handle) -> Transform_Handle {
	w := ctx_world()
	h := tH
	for h != (Transform_Handle{}) {
		if _, c := transform_get_comp(h, Canvas); c != nil do return h
		t := pool_get(&w.transforms, Handle(h))
		if t == nil do break
		h = Transform_Handle(t.parent.handle)
	}
	return {}
}

// The frame a RectTransform node's position lives in: its parent's rect and
// xform, the parent's pivot point in that rect (0.5 for a parent without a
// RectTransform), and the node's own anchor reference point. ok=false when
// the node has no RectTransform or no canvas above it.
Rect_Frame :: struct {
	parent:       Rect,
	parent_xform: matrix[4, 4]f32,
	parent_pivot: [2]f32, // canvas units, in the parent's space
	anchor_ref:   [2]f32, // canvas units, in the parent's space
	rt:           ^RectTransform,
}

rect_frame :: proc(tH: Transform_Handle) -> (f: Rect_Frame, ok: bool) {
	_, rt := transform_get_comp(tH, RectTransform)
	if rt == nil do return {}, false
	canvas := canvas_of(tH)
	if canvas == (Transform_Handle{}) || canvas == tH do return {}, false
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return {}, false
	parent_tH := Transform_Handle(t.parent.handle)

	nodes := make([dynamic]Node_Rect, context.temp_allocator)
	canvas_resolve_placed(canvas, &nodes)
	for n in nodes {
		if n.tH != parent_tH do continue
		f.parent = n.rect
		f.parent_xform = n.xform
		f.parent_pivot = n.rect.pos + n.rect.size * 0.5
		if _, prt := transform_get_comp(parent_tH, RectTransform); prt != nil && prt.enabled {
			f.parent_pivot = n.rect.pos + n.rect.size * prt.pivot
		}
		lo := n.rect.pos + n.rect.size * rt.anchor_min
		hi := n.rect.pos + n.rect.size * rt.anchor_max
		f.anchor_ref = lo + (hi - lo) * rt.pivot
		f.rt = rt
		return f, true
	}
	return {}, false
}

// The node's pivot point in the parent's space, depth included.
rect_pivot_local :: proc(f: Rect_Frame) -> [3]f32 {
	p := f.anchor_ref + f.rt.anchored_position.xy
	return {p.x, p.y, f.rt.anchored_position.z}
}

// The node's position relative to the parent's pivot, in the parent's
// space, or its Transform position for a non-UI node.
transform_local_position :: proc(tH: Transform_Handle) -> [3]f32 {
	if f, ok := rect_frame(tH); ok {
		p := rect_pivot_local(f)
		return {p.x - f.parent_pivot.x, p.y - f.parent_pivot.y, p.z}
	}
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return {}
	return t.position
}

// Sets the node's position relative to the parent's pivot: converted into
// anchored_position for a UI node, written to the Transform otherwise.
transform_set_local_position :: proc(tH: Transform_Handle, local: [3]f32) {
	if f, ok := rect_frame(tH); ok {
		xy := f.parent_pivot + local.xy - f.anchor_ref
		f.rt.anchored_position = {xy.x, xy.y, local.z}
		return
	}
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return
	t.position = local
}

// The UI node's pivot point in canvas (world) space. ok=false for non-UI nodes.
rect_transform_world_position :: proc(tH: Transform_Handle) -> (pos: [3]f32, ok: bool) {
	f, found := rect_frame(tH)
	if !found do return {}, false
	p := rect_pivot_local(f)
	return (f.parent_xform * [4]f32{p.x, p.y, p.z, 1}).xyz, true
}

// Places the UI node's pivot at a canvas (world) point. ok=false for non-UI nodes.
rect_transform_set_world_position :: proc(tH: Transform_Handle, world: [3]f32) -> bool {
	f, found := rect_frame(tH)
	if !found do return false
	// Back into the parent's space: x and y against the anchor reference, z
	// as depth off the parent's plane.
	if abs(linalg.determinant(f.parent_xform)) < 1e-10 do return false
	local := (linalg.inverse(f.parent_xform) * [4]f32{world.x, world.y, world.z, 1}).xyz
	f.rt.anchored_position = {local.x - f.anchor_ref.x, local.y - f.anchor_ref.y, local.z}
	return true
}

// --- Graphics -------------------------------------------------------------------------------
//
// Every drawable UI component embeds Graphic as `using graphic: engine.Graphic`
// with the `inline:""` tag: the fields every graphic shares, serialized under
// "graphic" and drawn flat in the inspector. The package then registers the
// component type with the offset of that field and a populate proc, and the
// canvas collector below can find the Graphic on any node and ask for its
// geometry without knowing the type.

Graphic :: struct {
	color:          [4]f32 `decor:color()`,
	material:       Asset_GUID `ext:"mat"`, // shader/tint/properties; the quad's texture stays its own. empty = unlit
	raycast_target: bool, // takes pointer events (input)
}

// One quad in the node's rect space, canvas units, bottom-left origin.
Graphic_Quad :: struct {
	pos:                [2]f32,
	size:               [2]f32,
	skew:               [2]f32, // x shift of the bottom and the top edge (italic text); zero = a rect
	uvs:                [4][2]f32, // bl, br, tr, tl
	texture:            Asset_GUID,
	custom_corners:     [4][2]f32, // optional arbitrary 2D quad vertices (bl, br, tr, tl) for radial fills
	has_custom_corners: bool,
	corner_colors:      [4][4]f32, // optional per-corner vertex colors (bl, br, tr, tl) for dual-color / gradient / rich text
	has_corner_colors:  bool,
	use_unlit_solid:    bool,      // true = untextured unlit solid quad (e.g. rich-text <mark> highlight bar)
}

// The quad's corners through the node's transform, skew applied.
graphic_quad_corners :: proc(q: Graphic_Quad, m: matrix[4, 4]f32) -> [4][3]f32 {
	if q.has_custom_corners {
		return {
			rect_apply(m, q.custom_corners[0]),
			rect_apply(m, q.custom_corners[1]),
			rect_apply(m, q.custom_corners[2]),
			rect_apply(m, q.custom_corners[3]),
		}
	}
	x0, y0 := q.pos.x, q.pos.y
	x1, y1 := x0 + q.size.x, y0 + q.size.y
	return {
		rect_apply(m, {x0 + q.skew[0], y0}),
		rect_apply(m, {x1 + q.skew[0], y0}),
		rect_apply(m, {x1 + q.skew[1], y1}),
		rect_apply(m, {x0 + q.skew[1], y1}),
	}
}

// A registered graphic type. `populate` appends the quads a component draws
// inside `rect` (its resolved rect); the collector applies the node's
// transform, the canvas scale and the view.
Graphic_Desc :: struct {
	key:            TypeKey,
	graphic_offset: uintptr, // offset_of(T, graphic)
	populate:       proc(comp: rawptr, rect: Rect, out: ^[dynamic]Graphic_Quad),
}

_canvas_graphics: [dynamic]Graphic_Desc

// Process-global registry: never borrows the caller's allocator.
canvas_graphic_register :: proc(desc: Graphic_Desc) {
	context.allocator = runtime.default_allocator()
	if _canvas_graphics == nil do _canvas_graphics = make([dynamic]Graphic_Desc)
	for d in _canvas_graphics {
		if d.key == desc.key do return
	}
	append(&_canvas_graphics, desc)
}

// The first enabled registered graphic on a node: its component, its
// Graphic part and its descriptor. ok=false when the node draws nothing.
node_graphic :: proc(tH: Transform_Handle) -> (comp: rawptr, graphic: ^Graphic, desc: ^Graphic_Desc, ok: bool) {
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return
	for &d in _canvas_graphics {
		owned, idx := transform_find_comp(t, d.key)
		if idx < 0 do continue
		c := world_pool_get(w, owned.handle)
		if c == nil || !(cast(^CompData)c).enabled do continue
		return c, cast(^Graphic)(uintptr(c) + d.graphic_offset), &d, true
	}
	return
}

// The top of the transparent-sort range: every canvas draws after every
// sprite and particle. Canvases order by sort_order inside it, nodes by
// their index in the rect walk (hierarchy order).
CANVAS_SORTING_LAYER :: i32(127)

// The canvas collector (render_collect_commands): Game views draw each
// canvas over the viewport, canvas units mapped to pixels through the canvas
// scale and onto the near plane; the scene view draws it as the world rect
// at the origin. Previews show neither. One Draw_Quad per graphic quad, in
// the graphic's color and material.
canvas_collect_graphics :: proc(view: Render_View, out: ^[dynamic]Render_Command) {
	if view.kind == .Preview || len(_canvas_graphics) == 0 do return
	w := ctx_world()
	nodes := make([dynamic]Node_Rect, context.temp_allocator)
	quads := make([dynamic]Graphic_Quad, context.temp_allocator)

	it := pool_iterator(canvases(w))
	for canvas, _ in pool_next(&it) {
		if !canvas.enabled do continue
		if _canvas_scene_2d_override && _canvas_scene_2d_target_canvas != {} && canvas.owner != _canvas_scene_2d_target_canvas {
			continue
		}
		ct := pool_get(&w.transforms, Handle(canvas.owner))
		if ct == nil || !transform_active_in_hierarchy(canvas.owner) do continue
		if ct.render_layer & view.layer_mask == 0 do continue

		// A camera-space canvas is drawn by its camera only.
		if canvas.render_mode == .ScreenSpaceCamera && view.kind == .Game {
			if cam_tH := Transform_Handle(canvas.render_camera.handle); cam_tH != {} && cam_tH != view.camera do continue
		}
		screen := [2]f32{view.width, view.height} if view.kind == .Game else canvas_game_viewport()
		root, canvas_xform, in_world := canvas_placement(canvas.owner, screen)
		// ScreenSpaceOverlay & ScreenSpace3DTracked canvases (!in_world) belong in Scene 2D and Game view,
		// never as a giant 1920x1080 quad inside the 3D Scene3D viewport!
		if !in_world && view.kind == .SceneView && !_canvas_scene_2d_override && _canvas_suppress_overlay_in_scene_3d do continue
		scale := canvas_scale(canvas.owner, screen)

		// ScreenSpace3DTracked: rendered flat in screen space on top, with its 2D
		// position calculated from the unprojected 3D world transform.
		tracked_off: [2]f32
		if canvas.render_mode == .ScreenSpace3DTracked && view.kind == .Game {
			vis: bool
			tracked_off, vis = canvas_tracked_screen_offset(canvas, view, root, scale)
			if !vis do continue
		}

		clear(&nodes)
		canvas_resolve_rects(canvas.owner, root, &nodes)
		for n, i in nodes {
			if n.alpha <= 1e-4 do continue
			_, cr := transform_get_comp(n.tH, CanvasRenderer)
			if cr == nil || !cr.enabled do continue
			comp, g, desc, ok := node_graphic(n.tH)
			if !ok do continue

			is_ui_ov := (!in_world && view.kind == .Game)
			has_scissor := false
			scissor_rect: [4]i32
			if n.has_clip && is_ui_ov {
				px_x0 := (n.clip_rect.pos.x + tracked_off.x) * scale
				px_x1 := (n.clip_rect.pos.x + n.clip_rect.size.x + tracked_off.x) * scale
				px_y_bot := (n.clip_rect.pos.y + tracked_off.y) * scale
				px_y_top := (n.clip_rect.pos.y + n.clip_rect.size.y + tracked_off.y) * scale
				sx0 := i32(math.floor(clamp(px_x0, 0.0, view.width)))
				sx1 := i32(math.ceil(clamp(px_x1, 0.0, view.width)))
				sy0 := i32(math.floor(clamp(view.height - px_y_top, 0.0, view.height)))
				sy1 := i32(math.ceil(clamp(view.height - px_y_bot, 0.0, view.height)))
				sw := sx1 - sx0
				sh := sy1 - sy0
				if sw <= 0 || sh <= 0 do continue
				has_scissor = true
				scissor_rect = {sx0, sy0, sw, sh}
			}

			clear(&quads)
			desc.populate(comp, n.rect, &quads)
			key: Sort_Key
			key[0] = sort_key_word(CANVAS_SORTING_LAYER, canvas.sort_order, 0, 0)
			key[1] = sort_key_word(0, n.z_index, 0, u16(i))
			eff_color := g.color * cr.tint if cr.tinted else g.color
			eff_color.a *= n.alpha
			tint_mul := cr.tint if cr.tinted else [4]f32{1, 1, 1, 1}
			tint_mul.a *= n.alpha
			for q in quads {
				if !q.use_unlit_solid && asset_guid_is_empty(q.texture) do continue
				corners: [4][3]f32
				if in_world {
					corners = graphic_quad_corners(q, canvas_xform * n.xform)
				} else if view.kind == .Game {
					corners = graphic_quad_corners(q, n.xform)
					px: [4][2]f32
					for c, k in corners do px[k] = (c.xy + tracked_off) * scale
					corners = canvas_view_corners(view, px)
				} else {
					corners = graphic_quad_corners(q, n.xform)
				}
				dq := Draw_Quad{
					texture       = q.use_unlit_solid ? Asset_GUID{} : q.texture,
					material      = q.use_unlit_solid ? Asset_GUID{} : g.material,
					corners       = corners,
					uvs           = q.uvs,
					color         = eff_color,
					is_ui_overlay = is_ui_ov,
					has_scissor   = has_scissor,
					scissor_rect  = scissor_rect,
					untextured    = q.use_unlit_solid,
				}
				if q.has_corner_colors {
					dq.has_corner_colors = true
					for ci in 0 ..< 4 {
						dq.corner_colors[ci] = q.corner_colors[ci] * tint_mul
					}
				}
				append(out, Render_Command{
					key     = key,
					owner   = n.tH,
					variant = dq,
				})
			}
		}
	}
}

// --- Pointer -----------------------------------------------------------------------------
// The event system's pointer pass. Every frame canvas_pointer_update reads the
// mouse (viewport coordinates, see engine/input) and raycasts the canvases
// that carry a GraphicRaycaster: the topmost graphic with raycast_target under
// the pointer is `hovered`. The left button's press remembers its target
// (`pressed`, also `selected`, like Unity's EventSystem selecting on pointer
// down), and a release over that same target is a `clicked`, for one frame.
// Components read the state (ui_pointer) instead of receiving events; the
// mhgui package's Button is the first reader. Nothing while the application
// has no focus.

UI_Pointer :: struct {
	position: [2]f32, // viewport pixels, y down
	hovered:  Transform_Handle,
	pressed:  Transform_Handle, // where the left button went down, until it comes up
	selected: Transform_Handle, // the last node pressed on; pressing on nothing clears it
	clicked:  Transform_Handle, // released this frame over the node it was pressed on
}

@(private = "file") _ui_pointer: UI_Pointer

ui_pointer :: proc() -> UI_Pointer {
	return _ui_pointer
}

ui_is_pointer_over_ui :: proc() -> bool {
	return _ui_pointer.hovered != {} || _ui_pointer.pressed != {}
}

ui_set_selected :: proc(node: Transform_Handle) {
	_ui_pointer.selected = node
}

ui_submit_pressed :: proc() -> bool {
	return input.key_pressed(.RETURN) || input.key_pressed(.KP_ENTER) || input.key_pressed(.SPACE) || input.gamepad_pressed(.SOUTH)
}

ui_cancel_pressed :: proc() -> bool {
	return input.key_pressed(.ESCAPE) || input.gamepad_pressed(.EAST)
}

@(private = "file")
_ui_stick_last_dir: [2]i32
@(private = "file")
_ui_stick_repeat_timer: f32

ui_nav_move_pressed :: proc(dt: f32 = 0) -> [2]i32 {
	dir: [2]i32
	if input.key_pressed(.LEFT) || input.gamepad_pressed(.DPAD_LEFT)   do dir.x -= 1
	if input.key_pressed(.RIGHT) || input.gamepad_pressed(.DPAD_RIGHT) do dir.x += 1
	if input.key_pressed(.UP) || input.gamepad_pressed(.DPAD_UP)       do dir.y -= 1
	if input.key_pressed(.DOWN) || input.gamepad_pressed(.DPAD_DOWN)   do dir.y += 1
	if input.key_pressed(.TAB) {
		if input.key_down(.LSHIFT) || input.key_down(.RSHIFT) do dir.y -= 1
		else do dir.y += 1
	}

	// Left thumbstick directional repeat (deadzone 0.55, 0.35s initial delay, 0.15s repeat).
	sx := input.gamepad_axis(.LEFTX)
	sy := input.gamepad_axis(.LEFTY)
	sdir: [2]i32
	if abs(sx) >= 0.55 || abs(sy) >= 0.55 {
		if abs(sx) >= abs(sy) {
			sdir.x = sx > 0 ? 1 : -1
		} else {
			sdir.y = sy > 0 ? 1 : -1
		}
	}
	if sdir == {0, 0} {
		_ui_stick_last_dir = {}
		_ui_stick_repeat_timer = 0
	} else if sdir != _ui_stick_last_dir {
		_ui_stick_last_dir = sdir
		_ui_stick_repeat_timer = 0.35
		if dir == {0, 0} do dir = sdir
	} else if dt > 0 {
		_ui_stick_repeat_timer -= dt
		if _ui_stick_repeat_timer <= 0 {
			_ui_stick_repeat_timer = 0.15
			if dir == {0, 0} do dir = sdir
		}
	}

	dir.x = clamp(dir.x, -1, 1)
	dir.y = clamp(dir.y, -1, 1)
	return dir
}

// Converts a viewport pixel coordinate (origin top-left, y down) into normalized
// `[0..1, 0..1]` local rect coordinates inside UI node `tH` (used by Slider drag).
canvas_screen_to_node_normalized :: proc(tH: Transform_Handle, point: [2]f32, viewport: [2]f32) -> (uv: [2]f32, ok: bool) {
	canvas_tH := canvas_of(tH)
	if canvas_tH == {} do return {}, false
	root, xform, in_world := canvas_placement(canvas_tH, viewport)
	_, canvas := transform_get_comp(canvas_tH, Canvas)
	cp: [2]f32
	if in_world {
		cam := camera_active()
		if canvas != nil && canvas.render_mode == .ScreenSpaceCamera {
			if _, rc := transform_get_comp(Transform_Handle(canvas.render_camera.handle), Camera); rc != nil do cam = rc
		}
		if cam == nil do return {}, false
		ray := camera_screen_ray(cam, point, viewport)
		origin := (xform * [4]f32{0, 0, 0, 1}).xyz
		normal := linalg.normalize0((xform * [4]f32{0, 0, 1, 0}).xyz)
		denom := linalg.dot(ray.direction, normal)
		if math.abs(denom) < 1e-6 do return {}, false
		t := linalg.dot(origin - ray.origin, normal) / denom
		if t < 0 || abs(linalg.determinant(xform)) < 1e-10 do return {}, false
		local := linalg.inverse(xform) * [4]f32{ray.origin.x + ray.direction.x * t, ray.origin.y + ray.direction.y * t, ray.origin.z + ray.direction.z * t, 1}
		cp = local.xy
	} else {
		scale := canvas_scale(canvas_tH, viewport)
		cp = {point.x / max(scale, 0.0001), (viewport.y - point.y) / max(scale, 0.0001)}
		if canvas != nil && canvas.render_mode == .ScreenSpace3DTracked {
			if cam := camera_active(); cam != nil {
				rv := camera_render_view(cam, viewport.x, viewport.y)
				tracked_off, vis := canvas_tracked_screen_offset(canvas, rv, root, scale)
				if !vis do return {}, false
				cp -= tracked_off
			}
		}
	}
	nodes := make([dynamic]Node_Rect, context.temp_allocator)
	canvas_resolve_rects(canvas_tH, root, &nodes)
	for n in nodes {
		if n.tH != tH do continue
		if n.rect.size.x <= 1e-5 || n.rect.size.y <= 1e-5 do return {}, false
		lp := cp
		if abs(linalg.determinant(n.xform)) > 1e-10 {
			lp = (linalg.inverse(n.xform) * [4]f32{cp.x, cp.y, 0, 1}).xy
		}
		uv = {
			clamp((lp.x - n.rect.pos.x) / n.rect.size.x, 0.0, 1.0),
			clamp((lp.y - n.rect.pos.y) / n.rect.size.y, 0.0, 1.0),
		}
		return uv, true
	}
	return {}, false
}

canvas_pointer_update :: proc() {
	p := &_ui_pointer
	p.clicked = {}
	if !application_is_focused() {
		p.hovered = {}
		return
	}
	p.position = input.mouse_position()
	p.hovered = canvas_raycast(p.position, input.viewport_size())
	if input.mouse_pressed(.Left) {
		p.pressed = p.hovered
		p.selected = p.hovered
	}
	if input.mouse_released(.Left) {
		if p.pressed != {} && p.pressed == p.hovered do p.clicked = p.pressed
		p.pressed = {}
	}
}

// The topmost raycast-target graphic under a viewport point (pixels, y
// down), across the canvases with an enabled GraphicRaycaster, in draw
// order: higher sort_order over lower, higher z_index over lower, later
// nodes over earlier. {} when nothing is hit.
canvas_raycast :: proc(point: [2]f32, viewport: [2]f32) -> Transform_Handle {
	w := ctx_world()
	if w == nil || len(_canvas_graphics) == 0 do return {}

	Hit_Canvas :: struct {
		tH:              Transform_Handle,
		sort_order:      i32,
		ignore_reversed: bool,
	}
	hit_canvases := make([dynamic]Hit_Canvas, context.temp_allocator)
	it := pool_iterator(canvases(w))
	for canvas, _ in pool_next(&it) {
		if !canvas.enabled || !transform_active_in_hierarchy(canvas.owner) do continue
		_, rc := transform_get_comp(canvas.owner, GraphicRaycaster)
		if rc == nil || !rc.enabled do continue
		append(&hit_canvases, Hit_Canvas{canvas.owner, canvas.sort_order, rc.ignore_reversed_graphics})
	}
	slice.stable_sort_by(hit_canvases[:], proc(a, b: Hit_Canvas) -> bool { return a.sort_order < b.sort_order })

	// Overlay and ScreenSpace3DTracked canvases lie over camera-space and world ones, so they are
	// tested last and win.
	slice.stable_sort_by(hit_canvases[:], proc(a, b: Hit_Canvas) -> bool {
		_, ca := transform_get_comp(a.tH, Canvas)
		_, cb := transform_get_comp(b.tH, Canvas)
		oa := ca != nil && (ca.render_mode == .ScreenSpaceOverlay || ca.render_mode == .ScreenSpace3DTracked)
		ob := cb != nil && (cb.render_mode == .ScreenSpaceOverlay || cb.render_mode == .ScreenSpace3DTracked)
		return !oa && ob
	})

	hit: Transform_Handle
	nodes := make([dynamic]Node_Rect, context.temp_allocator)
	for c in hit_canvases {
		root, xform, in_world := canvas_placement(c.tH, viewport)
		_, canvas := transform_get_comp(c.tH, Canvas)
		cp: [2]f32
		if in_world {
			// The pointer's camera ray against the canvas plane, in canvas units.
			cam := camera_active()
			if canvas != nil && canvas.render_mode == .ScreenSpaceCamera {
				if _, rc := transform_get_comp(Transform_Handle(canvas.render_camera.handle), Camera); rc != nil do cam = rc
			}
			if cam == nil do continue
			ray := camera_screen_ray(cam, point, viewport)
			origin := (xform * [4]f32{0, 0, 0, 1}).xyz
			normal := linalg.normalize0((xform * [4]f32{0, 0, 1, 0}).xyz)
			denom := linalg.dot(ray.direction, normal)
			if math.abs(denom) < 1e-6 do continue
			t := linalg.dot(origin - ray.origin, normal) / denom
			if t < 0 do continue
			if abs(linalg.determinant(xform)) < 1e-10 do continue
			local := linalg.inverse(xform) * [4]f32{ray.origin.x + ray.direction.x * t, ray.origin.y + ray.direction.y * t, ray.origin.z + ray.direction.z * t, 1}
			cp = local.xy
		} else {
			scale := canvas_scale(c.tH, viewport)
			// Viewport y is down, canvas y is up.
			cp = {point.x / scale, (viewport.y - point.y) / scale}
			if canvas != nil && canvas.render_mode == .ScreenSpace3DTracked {
				if cam := camera_active(); cam != nil {
					rv := camera_render_view(cam, viewport.x, viewport.y)
					tracked_off, vis := canvas_tracked_screen_offset(canvas, rv, root, scale)
					if !vis do continue
					cp -= tracked_off
				}
			}
		}
		clear(&nodes)
		canvas_resolve_rects(c.tH, root, &nodes)
		best_z: i32 = min(i32)
		has_canvas_hit := false
		for n in nodes {
			if !n.blocks_raycasts do continue
			if n.has_clip {
				if cp.x < n.clip_rect.pos.x || cp.x > n.clip_rect.pos.x + n.clip_rect.size.x ||
				   cp.y < n.clip_rect.pos.y || cp.y > n.clip_rect.pos.y + n.clip_rect.size.y {
					continue
				}
			}
			_, cr := transform_get_comp(n.tH, CanvasRenderer)
			if cr == nil || !cr.enabled do continue
			_, g, _, ok := node_graphic(n.tH)
			if !ok || !g.raycast_target do continue
			corners := rect_corners(n.rect, n.xform)
			if c.ignore_reversed && _quad_reversed(corners) do continue
			if _point_in_quad(cp, corners) && (!has_canvas_hit || n.z_index >= best_z) {
				hit = n.tH
				best_z = n.z_index
				has_canvas_hit = true
			}
		}
	}
	return hit
}

// The quad's winding on the canvas plane: negative area means a transform
// flipped it, so it faces away.
@(private = "file")
_quad_reversed :: proc(c: [4][3]f32) -> bool {
	a := c[1].xy - c[0].xy
	b := c[3].xy - c[0].xy
	return a.x * b.y - a.y * b.x < 0
}

@(private = "file")
_point_in_quad :: proc(p: [2]f32, c: [4][3]f32) -> bool {
	in_tri :: proc(p, a, b, c: [2]f32) -> bool {
		area2 := (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
		if abs(area2) <= 1e-6 do return false
		s1 := (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
		s2 := (c.x - b.x) * (p.y - b.y) - (c.y - b.y) * (p.x - b.x)
		s3 := (a.x - c.x) * (p.y - c.y) - (a.y - c.y) * (p.x - c.x)
		neg := s1 < 0 || s2 < 0 || s3 < 0
		pos := s1 > 0 || s2 > 0 || s3 > 0
		return !(neg && pos)
	}
	return in_tri(p, c[0].xy, c[1].xy, c[2].xy) || in_tri(p, c[0].xy, c[2].xy, c[3].xy)
}

// --- Game View / Scene 2D Interactive Overlay Hook ------------------------------------

Game_View_Overlay_Proc :: #type proc(img_min, img_max: [2]f32, is_hovered, is_focused: bool)

@(private = "file")
_game_view_overlays: [dynamic]Game_View_Overlay_Proc

game_view_overlay_register :: proc(cb: Game_View_Overlay_Proc) {
	if cb == nil do return
	context.allocator = runtime.default_allocator()
	for existing in _game_view_overlays {
		if existing == cb do return
	}
	append(&_game_view_overlays, cb)
}

game_view_overlay_draw :: proc(img_min, img_max: [2]f32, is_hovered, is_focused: bool) {
	for cb in _game_view_overlays {
		if cb != nil {
			cb(img_min, img_max, is_hovered, is_focused)
		}
	}
}

