package engine

// Camera + render-command pipeline on the gfx package (docs/SDL3Renderer.md).
// Cameras collect per-frame command lists (temp allocator) from the world's
// renderer pools and execute them through gfx draws. The editor scene view
// reuses the SAME collect/execute path with its own (non-component) camera,
// so game view and scene view render identically by construction.

import gfx "gfx"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:simd"
import "core:slice"

PIXELS_PER_UNIT :: 100.0

// Generic post-scene overlay render hook (zero-alloc fixed table) so optional
// plugins (e.g., `haati_demos` SDFTestBall) can draw custom transparent overlays
// without coupling `haati/engine` to demo components.
Render_Overlay_Hook :: proc(view: Render_View)

@(private = "file") _render_overlay_hooks: [16]Render_Overlay_Hook
@(private = "file") _render_overlay_hook_count: int

render_register_overlay_hook :: proc(fn: Render_Overlay_Hook) {
	if fn == nil do return
	for i in 0 ..< _render_overlay_hook_count {
		if _render_overlay_hooks[i] == fn do return
	}
	if _render_overlay_hook_count < len(_render_overlay_hooks) {
		_render_overlay_hooks[_render_overlay_hook_count] = fn
		_render_overlay_hook_count += 1
	}
}

render_unregister_overlay_hook :: proc(fn: Render_Overlay_Hook) {
	if fn == nil do return
	for i in 0 ..< _render_overlay_hook_count {
		if _render_overlay_hooks[i] == fn {
			_render_overlay_hook_count -= 1
			_render_overlay_hooks[i] = _render_overlay_hooks[_render_overlay_hook_count]
			_render_overlay_hooks[_render_overlay_hook_count] = nil
			return
		}
	}
}

// Unity's CameraType: which surface a view renders. Collectors differentiate
// — the particles edit preview draws in scene views but never in an
// edit-mode game view.
View_Kind :: enum u8 {
	Game,      // a scene Camera component
	SceneView, // the editor's scene view
	Preview,   // thumbnails and inspector previews
}

Render_View :: struct {
	view, proj:     matrix[4, 4]f32,
	view_proj:      matrix[4, 4]f32,
	inv_view_proj:  matrix[4, 4]f32,
	cam_pos:        [3]f32, // camera world position (specular shaders, LOD later)
	width, height:  f32, // viewport pixels (screen->ray, gizmo sizing)
	layer_mask:     u32,
	kind:           View_Kind,
	camera:         Transform_Handle, // the Camera node a Game view renders for; {} for editor views
	frustum_planes: [6][4]f32,        // Gribb-Hartmann normalized planes (nx, ny, nz, d): L, R, B, T, Near, Far
	has_frustum:    bool,
}

// Alpha-blended commands sort by a lexicographic multi-level key — collectors
// build it (sprite layout: packages/sprites/sprite_sort.odin). 4 levels (32 B)
// supports 3 nested SpriteSortingGroups + leaf sprite while halving command
// sort-key footprint; single-level keys fast-path in one 64-bit register compare.
SORT_KEY_LEVELS :: 4

Sort_Key :: [SORT_KEY_LEVELS]u64

sort_key_less :: #force_inline proc(a, b: Sort_Key) -> bool {
	if a[0] != b[0] do return a[0] < b[0]
	if (a[1] | b[1]) == 0 do return false
	for i in 1 ..< SORT_KEY_LEVELS {
		if a[i] != b[i] do return a[i] < b[i]
	}
	return false
}

// One transparent-sort word — the packing convention every alpha-blended
// collector shares, so sprites and particles interleave correctly:
//   layer:8 (biased) | order:16 (biased) | ~depth:24 | seq:16
// Depth quantization: positive f32 bit patterns are monotonic as integers,
// so the top 24 bits of the view-space distance's bit pattern order
// correctly without knowing near/far; inverted so a larger distance
// (farther) yields a smaller word (drawn first, back-to-front).
sort_key_word :: proc(layer, order: i32, view_depth: f32, seq: u16) -> u64 {
	l := u64(u32(clamp(layer, -128, 127) + 128))
	o := u64(u32(clamp(order, -32768, 32767) + 32768))
	d := u64(transmute(u32)max(view_depth, 0) >> 8) & 0xFFFFFF
	d = 0xFFFFFF - d
	return l << 56 | o << 40 | d << 16 | u64(seq)
}

// View-space distance of a world position (right-handed view looks down -Z,
// larger = farther) — the depth every collector feeds sort_key_word.
sort_key_depth :: proc(view: Render_View, world_pos: [3]f32) -> f32 {
	pos4 := view.view * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1}
	return -pos4.z
}

// Full-texture uvs, bl br tr tl. uv origin is top-left (stb rows are
// top-down), so bl/br carry v=1 and tr/tl v=0.
QUAD_UVS_FULL :: [4][2]f32{{0, 1}, {1, 1}, {1, 0}, {0, 0}}

// A textured quad with a transparent sort key — sprites, any 2D emitter.
Draw_Quad :: struct {
	texture:           Asset_GUID,
	material:          Asset_GUID, // shader/tint/properties; texture stays the quad's own. empty = unlit
	corners:           [4][3]f32, // world-space bl, br, tr, tl — shared with picking
	uvs:               [4][2]f32, // per corner; QUAD_UVS_FULL for the whole texture, a sub-rect for slices
	color:             [4]f32,
	corner_colors:     [4][4]f32, // optional per-corner vertex colors (bl, br, tr, tl)
	has_corner_colors: bool,
	untextured:        bool,      // true = bind built-in 1x1 white texture (rich-text highlight quads)
	is_ui_overlay:     bool,      // true = ScreenSpaceOverlay / 3DTracked Game HUD (rendered post-PostFX in direct sRGB)
	has_scissor:       bool,
	scissor_rect:      [4]i32,    // pixel rect [x, y, w, h] when has_scissor is true
}

Draw_Mesh :: struct {
	mesh:          Asset_GUID,
	part:          i32, // resolved FILE-ORDER part: 0 = whole model, N = glTF mesh N-1 (mesh_filter_part)
	materials:     []Asset_GUID, // per-submesh; view into the renderer's array (frame lifetime). missing/empty = white unlit
	model:         matrix[4, 4]f32,
	// Posed vertices from a SkinnedMeshRenderer, drawn instead of the asset's
	// own buffers. The asset is still loaded, for its submesh ranges and
	// materials. nil for a static draw.
	skinned:       ^gfx.Mesh,
	// Hardware wireframe overlay: if non-nil and wire_color.a > 0, renders line topology
	wire_mesh:     ^gfx.Mesh,
	wire_color:    [4]f32,
	// Heatmap / weight paint mode: draws unlit with white texture so vertex heat colors are 100% vibrant
	unlit_heatmap: bool,
	// Opt out of GPU shadow map casting (cast_shadows = false / translucent / unlit overlays)
	no_shadow:        bool,
	// Explicit world-space bounds (e.g. posed skinned meshes whose `model` is identity).
	has_world_bounds: bool,
	world_bounds_min: [3]f32,
	world_bounds_max: [3]f32,
}

Render_Command :: struct {
	key:     Sort_Key, // alpha-blended quads only; zero for meshes
	// The transform whose renderer emits the command. The editor picks,
	// outlines and frames package renderers by the quads they draw.
	owner:   Transform_Handle,
	variant: union #no_nil {
		Draw_Mesh,
		Draw_Quad,
	},
}

Ray :: struct {
	origin, direction: [3]f32,
}

// Highest-order enabled camera — for game logic queries (mouse rays).
// Rendering iterates ALL enabled cameras (render_world_cameras).
camera_active :: proc() -> ^Camera {
	world := ctx_world()
	best: ^Camera
	best_order: i32 = min(i32)
	it := pool_iterator(cameras(world))
	for cam, _ in pool_next(&it) {
		if !cam.enabled do continue
		if !transform_active_in_hierarchy(cam.owner) do continue
		if cam.order > best_order {
			best_order = cam.order
			best = cam
		}
	}
	return best
}

_extract_frustum_planes :: #force_inline proc(vp: matrix[4, 4]f32) -> (planes: [6][4]f32, valid: bool) {
	return gfx.frustum_extract_planes(vp)
}

// Tests whether a world-space sphere intersects or lies inside `view`'s frustum (`REV-10`).
render_view_frustum_test_sphere :: #force_inline proc(view: Render_View, center: [3]f32, radius: f32) -> bool {
	return gfx.frustum_sphere_visible(view.frustum_planes, view.has_frustum, center, radius)
}

// Tests whether a local-space AABB (`aabb_min`, `aabb_max`) transformed by `model`
// intersects or lies inside `view`'s frustum using Arvo's O(1) abs-extent projection (`REV-10`).
render_view_frustum_test_aabb :: proc(view: Render_View, aabb_min, aabb_max: [3]f32, model: matrix[4, 4]f32) -> bool {
	if !view.has_frustum do return true
	local_center  := (aabb_min + aabb_max) * 0.5
	local_extents := (aabb_max - aabb_min) * 0.5
	if local_extents.x < 0 || local_extents.y < 0 || local_extents.z < 0 do return true

	wc4 := model * [4]f32{local_center.x, local_center.y, local_center.z, 1.0}
	wc  := wc4.xyz
	wx  := abs(model[0, 0]) * local_extents.x + abs(model[0, 1]) * local_extents.y + abs(model[0, 2]) * local_extents.z
	wy  := abs(model[1, 0]) * local_extents.x + abs(model[1, 1]) * local_extents.y + abs(model[1, 2]) * local_extents.z
	wz  := abs(model[2, 0]) * local_extents.x + abs(model[2, 1]) * local_extents.y + abs(model[2, 2]) * local_extents.z

	// 4-wide SIMD test across L, R, B, T side planes.
	p0, p1, p2, p3 := view.frustum_planes[0], view.frustum_planes[1], view.frustum_planes[2], view.frustum_planes[3]
	px4 := #simd[4]f32{p0.x, p1.x, p2.x, p3.x}
	py4 := #simd[4]f32{p0.y, p1.y, p2.y, p3.y}
	pz4 := #simd[4]f32{p0.z, p1.z, p2.z, p3.z}
	pw4 := #simd[4]f32{p0.w, p1.w, p2.w, p3.w}
	wx4 := #simd[4]f32{wx, wx, wx, wx}
	wy4 := #simd[4]f32{wy, wy, wy, wy}
	wz4 := #simd[4]f32{wz, wz, wz, wz}
	cx4 := #simd[4]f32{wc.x, wc.x, wc.x, wc.x}
	cy4 := #simd[4]f32{wc.y, wc.y, wc.y, wc.y}
	cz4 := #simd[4]f32{wc.z, wc.z, wc.z, wc.z}
	z4  := #simd[4]f32{0, 0, 0, 0}
	r4 := simd.abs(px4) * wx4 + simd.abs(py4) * wy4 + simd.abs(pz4) * wz4
	s4 := px4 * cx4 + py4 * cy4 + pz4 * cz4 + pw4
	if simd.reduce_or(simd.lanes_lt(s4 + r4, z4)) != 0 {
		return false
	}
	for pi in 4 ..< 6 {
		p := view.frustum_planes[pi]
		r := abs(p.x) * wx + abs(p.y) * wy + abs(p.z) * wz
		s := p.x * wc.x + p.y * wc.y + p.z * wc.z + p.w
		if s + r < 0 do return false
	}
	return true
}

render_view_make :: proc(view, proj: matrix[4, 4]f32, width, height: f32, layer_mask: u32, kind: View_Kind = .Game) -> Render_View {
	vp := proj * view
	// Camera world position = translation column of the inverted view matrix
	// (guarded against singular matrices so degenerate transforms never emit NaNs).
	inv_view := abs(linalg.determinant(view)) > 1e-10 ? linalg.inverse(view) : linalg.MATRIX4F32_IDENTITY
	inv_vp   := abs(linalg.determinant(vp))   > 1e-12 ? linalg.inverse(vp)   : linalg.MATRIX4F32_IDENTITY
	planes, has_frustum := _extract_frustum_planes(vp)
	return Render_View{
		view           = view,
		proj           = proj,
		view_proj      = vp,
		inv_view_proj  = inv_vp,
		cam_pos        = {inv_view[0, 3], inv_view[1, 3], inv_view[2, 3]},
		width          = width,
		height         = height,
		layer_mask     = layer_mask,
		kind           = kind,
		frustum_planes = planes,
		has_frustum    = has_frustum,
	}
}

// View from the camera transform's world rotation (forward = -Z column,
// up = +Y column); projection honors the component's projection mode,
// fov/orthographic_size, and near/far clip planes.
camera_render_view :: proc(cam: ^Camera, width, height: f32) -> Render_View {
	tw := transform_world(Transform_Handle(cam.owner))
	rot := quat_to_matrix3(tw.rotation)
	forward := [3]f32{-rot[0, 2], -rot[1, 2], -rot[2, 2]}
	up := [3]f32{rot[0, 1], rot[1, 1], rot[2, 1]}
	shake_local := camera_current_shake_offset()
	eye_pos := tw.position + rot * shake_local
	view := linalg.matrix4_look_at_f32(eye_pos, eye_pos + forward, up)
	aspect := width / max(height, 1)
	proj: matrix[4, 4]f32
	if cam.projection == .Orthographic {
		half_h := cam.orthographic_size > 0 ? cam.orthographic_size : 5.0
		half_w := half_h * aspect
		proj = gfx.matrix4_ortho_z01(-half_w, half_w, -half_h, half_h, cam.near_clip, cam.far_clip)
	} else {
		proj = gfx.matrix4_perspective_z01(math.to_radians(cam.fov), aspect, cam.near_clip, cam.far_clip)
	}
	rv := render_view_make(view, proj, width, height, cam.render_layer_mask)
	rv.camera = Transform_Handle(cam.owner)
	return rv
}

// Unprojects a viewport pixel (origin top-left) into a world ray. Replaces
// rl.GetScreenToWorldRay for game code (turret_aim) and feeds scene picking.
render_view_screen_ray :: proc(view: Render_View, px, py: f32) -> Ray {
	ndc_x := 2 * px / max(view.width, 1) - 1
	ndc_y := 1 - 2 * py / max(view.height, 1)
	near4 := view.inv_view_proj * [4]f32{ndc_x, ndc_y, 0, 1} // z01: near plane at 0
	far4 := view.inv_view_proj * [4]f32{ndc_x, ndc_y, 1, 1}
	near := abs(near4.w) > 1e-6 ? (near4.xyz / near4.w) : view.cam_pos
	far  := abs(far4.w)  > 1e-6 ? (far4.xyz  / far4.w)  : (near + [3]f32{0, 0, -1})
	dir := far - near
	dlen := linalg.length(dir)
	return Ray{origin = near, direction = dlen > 1e-6 ? (dir / dlen) : [3]f32{0, 0, -1}}
}

camera_screen_ray :: proc(cam: ^Camera, screen_pos: [2]f32, viewport: [2]f32) -> Ray {
	view := camera_render_view(cam, viewport.x, viewport.y)
	return render_view_screen_ray(view, screen_pos.x, screen_pos.y)
}

trs_matrix :: proc(position: [3]f32, rotation: [4]f32, scale: [3]f32) -> matrix[4, 4]f32 {
	q := quaternion(x = rotation.x, y = rotation.y, z = rotation.z, w = rotation.w)
	return linalg.matrix4_from_trs_f32(position, q, scale)
}

// Decomposes a TRS 4x4 affine matrix into `(position, rotation_xyzw, scale)`,
// preserving negative handedness cleanly on Z when determinant < 0.
trs_decompose :: proc(m: matrix[4, 4]f32) -> (pos: [3]f32, rot: [4]f32, scl: [3]f32) {
	pos = {m[0, 3], m[1, 3], m[2, 3]}
	c0 := [3]f32{m[0, 0], m[1, 0], m[2, 0]}
	c1 := [3]f32{m[0, 1], m[1, 1], m[2, 1]}
	c2 := [3]f32{m[0, 2], m[1, 2], m[2, 2]}
	sx := linalg.length(c0)
	sy := linalg.length(c1)
	sz := linalg.length(c2)
	if linalg.dot(linalg.cross(c0, c1), c2) < 0 {
		sz = -sz
		c2 = -c2
	}
	scl = {sx, sy, sz}
	r0 := (c0 / sx) if abs(sx) > 1e-6 else [3]f32{1, 0, 0}
	r1 := (c1 / sy) if abs(sy) > 1e-6 else [3]f32{0, 1, 0}
	r2 := (c2 / abs(sz)) if abs(sz) > 1e-6 else [3]f32{0, 0, 1}
	rm := matrix[3, 3]f32{
		r0.x, r1.x, r2.x,
		r0.y, r1.y, r2.y,
		r0.z, r1.z, r2.z,
	}
	q := linalg.quaternion_from_matrix3(rm)
	q_len := linalg.length(q)
	if q_len > 1e-6 {
		inv_q := f32(1.0) / q_len
		rot = {imag(q) * inv_q, jmag(q) * inv_q, kmag(q) * inv_q, real(q) * inv_q}
	} else {
		rot = {0, 0, 0, 1}
	}
	return pos, rot, scl
}

// A collector appends commands for the renderers it owns that are visible to
// `view` (enabled, active in hierarchy, layer mask intersecting). `out` lives
// on the temp allocator. Packages register theirs once at an init phase —
// the registry is the seam that lets renderer components live outside the
// engine. Collection order does not matter: render_execute sorts the
// combined list.
Render_Collector :: proc(view: Render_View, out: ^[dynamic]Render_Command)

// Process-lifetime registry on the default allocator — registration must not
// capture the caller's context allocator (a test-local or temp allocator
// would free the backing array under the registry).
_render_collectors: [dynamic]Render_Collector

@(init)
_render_collectors_init :: proc "contextless" () {
	context = runtime.default_context()
	_render_collectors = make([dynamic]Render_Collector, runtime.default_allocator())
}

render_register_collector :: proc(c: Render_Collector) {
	append(&_render_collectors, c)
}

@(private = "file")
_frame_probe_mesh_cache: struct {
	frame_idx:     u64,
	world_ptr:     rawptr,
	view_kind:     View_Kind,
	cmds:          [dynamic]Render_Command,
	xform_frame:   u64,
	xform_world:   rawptr,
}

@(phase={key=Shutdown})
_render_probe_cache_shutdown :: proc() {
	delete(_frame_probe_mesh_cache.cmds)
	_frame_probe_mesh_cache = {}
}

// Appends commands for every renderer visible to `view`: the engine's
// built-in collectors, then every registered one. meshes=false leaves out the
// engine's mesh and skinned mesh renderers: the editor's quad queries need
// neither, and collecting skinned meshes poses them for the frame.
render_collect_commands :: proc(view: Render_View, out: ^[dynamic]Render_Command, meshes := true, canvases := true, collectors := true) {
	w := ctx_world()
	transform_update_world_parallel(w)
	if gfx.device() != nil && gfx.frame_index > 0 && w != nil {
		_frame_probe_mesh_cache.xform_frame = gfx.frame_index
		_frame_probe_mesh_cache.xform_world = rawptr(w)
	}
	if meshes {
		_collect_mesh_renderers(view, out)
		skinned_mesh_collect(out, view) // component_SkinnedMeshRenderer.odin
	}
	if canvases {
		canvas_collect_graphics(view, out) // the canvas tree (ui_canvas.odin)
	}
	if collectors {
		for c in _render_collectors do c(view, out)
	}
}

// Collects all opaque scene meshes (MeshRenderer, SkinnedMeshRenderer, CSG, etc.) ONCE
// per frame without view frustum culling so shadow cascades and reflection probe faces share
// a single unculled mesh list instead of re-traversing the ECS world multiple times per frame.
render_collect_probe_meshes :: proc(view_kind: View_Kind, out: ^[dynamic]Render_Command) {
	w := ctx_world()
	if w == nil do return
	if gfx.device() != nil && gfx.frame_index > 0 {
		same_world_view := _frame_probe_mesh_cache.view_kind == view_kind ||
		                   (_frame_probe_mesh_cache.view_kind != .Preview && view_kind != .Preview)
		if _frame_probe_mesh_cache.frame_idx == gfx.frame_index &&
		   _frame_probe_mesh_cache.world_ptr == rawptr(w) &&
		   same_world_view {
			append(out, .._frame_probe_mesh_cache.cmds[:])
			return
		}
	}
	if !(gfx.device() != nil && gfx.frame_index > 0 &&
	     _frame_probe_mesh_cache.xform_frame == gfx.frame_index &&
	     _frame_probe_mesh_cache.xform_world == rawptr(w)) {
		transform_update_world_parallel(w)
		if gfx.device() != nil && gfx.frame_index > 0 {
			_frame_probe_mesh_cache.xform_frame = gfx.frame_index
			_frame_probe_mesh_cache.xform_world = rawptr(w)
		}
	}
	start_len := len(out^)
	probe_view := Render_View{
		layer_mask  = ~u32(0),
		kind        = view_kind,
		has_frustum = false,
	}
	_collect_mesh_renderers(probe_view, out)
	skinned_mesh_collect(out, probe_view)
	for c in _render_collectors do c(probe_view, out)

	if gfx.device() != nil && gfx.frame_index > 0 {
		added := out^[start_len:]
		if _frame_probe_mesh_cache.cmds == nil {
			_frame_probe_mesh_cache.cmds = make([dynamic]Render_Command, 0, max(len(added), 32), runtime.default_allocator())
		} else {
			clear(&_frame_probe_mesh_cache.cmds)
		}
		for &cmd in added {
			if _, is_mesh := cmd.variant.(Draw_Mesh); is_mesh {
				append(&_frame_probe_mesh_cache.cmds, cmd)
			}
		}
		_frame_probe_mesh_cache.frame_idx = gfx.frame_index
		_frame_probe_mesh_cache.world_ptr = rawptr(w)
		_frame_probe_mesh_cache.view_kind = view_kind
	}
}

@(private = "file")
_Filter_Probe_Ctx :: struct {
	view:     Render_View,
	all_cmds: []Render_Command,
	keep:     []u8,
}

@(private = "file")
_draw_mesh_sort_center :: #force_inline proc(dm: Draw_Mesh) -> [3]f32 {
	if dm.has_world_bounds {
		return (dm.world_bounds_min + dm.world_bounds_max) * 0.5
	}
	return {dm.model[0, 3], dm.model[1, 3], dm.model[2, 3]}
}

@(private = "file")
_draw_mesh_passes_frustum :: #force_inline proc(view: Render_View, dm: Draw_Mesh) -> bool {
	if !view.has_frustum do return true
	if dm.has_world_bounds {
		return render_view_frustum_test_aabb(view, dm.world_bounds_min, dm.world_bounds_max, linalg.MATRIX4F32_IDENTITY)
	}
	if dm.skinned == nil && len(mesh_cache) > 0 {
		if m, ok := &mesh_cache[Mesh_Key{dm.mesh, dm.part}]; ok {
			if m.aabb_max != m.aabb_min {
				return render_view_frustum_test_aabb(view, m.aabb_min, m.aabb_max, dm.model)
			}
		}
	}
	return true
}

@(private = "file")
_filter_probe_cmd_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := (^_Filter_Probe_Ctx)(user_data)
	for i in start_idx ..< end_idx {
		cmd := &ctx.all_cmds[i]
		dm, is_mesh := cmd.variant.(Draw_Mesh)
		if !is_mesh do continue
		if !_draw_mesh_passes_frustum(ctx.view, dm) do continue
		ctx.keep[i] = 1
	}
}

// Filters pre-collected `all_cmds` against `view`'s frustum into `out`.
render_filter_probe_commands :: proc(view: Render_View, all_cmds: []Render_Command, out: ^[dynamic]Render_Command) {
	if len(all_cmds) >= 24 && view.has_frustum && job_system_worker_count() > 1 {
		keep := make([]u8, len(all_cmds), context.temp_allocator)
		fctx := _Filter_Probe_Ctx{
			view     = view,
			all_cmds = all_cmds,
			keep     = keep,
		}
		job_parallel_for(len(all_cmds), 8, _filter_probe_cmd_worker, &fctx)
		for k, i in keep {
			if k != 0 {
				append(out, all_cmds[i])
			}
		}
		return
	}
	for &cmd in all_cmds {
		dm, is_mesh := cmd.variant.(Draw_Mesh)
		if !is_mesh do continue
		if !_draw_mesh_passes_frustum(view, dm) do continue
		append(out, cmd)
	}
}

@(private = "file")
_Mesh_Collect_Item :: struct {
	owner:     Transform_Handle,
	mesh:      Asset_GUID,
	part:      i32,
	materials: []Asset_GUID,
	tw:        Transform_World,
	no_shadow: bool,
}

@(private = "file")
_Mesh_Collect_Ctx :: struct {
	view:     Render_View,
	items:    []_Mesh_Collect_Item,
	out_cmds: []Render_Command,
	out_vis:  []u8,
}

@(private = "file")
_build_mesh_render_command :: proc(view: Render_View, item: _Mesh_Collect_Item) -> (Render_Command, bool) {
	model := trs_matrix(item.tw.position, item.tw.rotation, item.tw.scale)

	// View frustum culling (`REV-10`): when the mesh is already resident in
	// `mesh_cache` with non-degenerate local bounds, test its world AABB
	// against the camera's 6 frustum planes before emitting a Draw_Mesh.
	if view.has_frustum && len(mesh_cache) > 0 {
		if m, ok := &mesh_cache[Mesh_Key{item.mesh, item.part}]; ok {
			if m.aabb_max != m.aabb_min {
				if !render_view_frustum_test_aabb(view, m.aabb_min, m.aabb_max, model) {
					return {}, false
				}
			}
		}
	}

	return Render_Command{
		owner = item.owner,
		variant = Draw_Mesh{
			mesh      = item.mesh,
			part      = item.part,
			materials = item.materials,
			model     = model,
			no_shadow = item.no_shadow,
		},
	}, true
}

@(private = "file")
_collect_mesh_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := (^_Mesh_Collect_Ctx)(user_data)
	for i in start_idx ..< end_idx {
		if cmd, ok := _build_mesh_render_command(ctx.view, ctx.items[i]); ok {
			ctx.out_cmds[i] = cmd
			ctx.out_vis[i] = 1
		}
	}
}

_collect_mesh_renderers :: proc(view: Render_View, out: ^[dynamic]Render_Command) {
	world := ctx_world()
	items := make([dynamic]_Mesh_Collect_Item, 0, min(mesh_renderers(world).count, 512), context.temp_allocator)

	mr_it := pool_iterator(mesh_renderers(world))
	for mr, _ in pool_next(&mr_it) {
		if !mr.enabled do continue

		t := pool_get(&world.transforms, Handle(mr.owner))
		if t == nil || !transform_active_in_hierarchy(mr.owner) do continue
		if t.render_layer & view.layer_mask == 0 do continue

		_, mf := transform_get_comp(Transform_Handle(mr.owner), MeshFilter)
		if mf == nil || asset_guid_is_empty(mf.mesh.guid) do continue
		part, part_ok := mesh_filter_part(mf)
		if !part_ok do continue

		tw := transform_world(Transform_Handle(mr.owner))
		sel_mesh := mf.mesh.guid
		sel_part := part
		if len(mr.lod_levels) > 0 && view.has_frustum {
			sel_mesh, sel_part = mesh_renderer_select_lod(mf.mesh.guid, part, mr.lod_levels[:], view.cam_pos, tw.position)
		}

		append(&items, _Mesh_Collect_Item{
			owner     = Transform_Handle(mr.owner),
			mesh      = sel_mesh,
			part      = sel_part,
			materials = mr.materials[:],
			tw        = tw,
			no_shadow = !mr.cast_shadows,
		})
	}

	if len(items) < 16 || job_system_worker_count() <= 1 {
		for item in items {
			if cmd, ok := _build_mesh_render_command(view, item); ok {
				append(out, cmd)
			}
		}
		return
	}

	out_cmds := make([]Render_Command, len(items), context.temp_allocator)
	out_vis  := make([]u8, len(items), context.temp_allocator)
	cctx := _Mesh_Collect_Ctx{
		view     = view,
		items    = items[:],
		out_cmds = out_cmds,
		out_vis  = out_vis,
	}
	job_parallel_for(len(items), 8, _collect_mesh_worker, &cctx)

	for v, i in out_vis {
		if v != 0 {
			append(out, out_cmds[i])
		}
	}
}

// Sorts and replays commands into the CURRENT gfx pass: opaque meshes first
// (depth-write pipeline handles their ordering; grouped by material to batch
// pipeline/texture binds), then alpha-blended quads by their sort key
// (lexicographic over levels — the sprite collector makes keys unique, so
// their order is total and deterministic regardless of sort stability).
// Every enabled Light (up to gfx.MAX_LIGHTS, the pool max) fills `buf` in pool
// order. The ambient floor is the first enabled light's. Returns the count and
// ambient; count 0 leaves the gfx default in effect.
scene_collect_lights :: proc(buf: []gfx.Light) -> (n: int, ambient: f32) {
	world := ctx_world()
	it := pool_iterator(lights(world))
	has_dir_ambient := false
	for l, _ in pool_next(&it) {
		if n >= len(buf) do break
		if !l.enabled do continue
		if !transform_active_in_hierarchy(l.owner) do continue

		tw := transform_world(Transform_Handle(l.owner))
		if l.type == .Directional && l.ambient > 0 {
			if !has_dir_ambient {
				ambient = l.ambient
				has_dir_ambient = true
			} else {
				ambient = max(ambient, l.ambient)
			}
		} else if !has_dir_ambient {
			ambient = max(ambient, l.ambient)
		}
		buf[n] = light_to_gfx(l, tw)
		n += 1
	}
	return n, ambient
}

@(private = "file")
_frame_light_cache: struct {
	frame_idx: u64,
	world_ptr: rawptr,
	count:     int,
	ambient:   f32,
	buf:       [gfx.MAX_LIGHTS]gfx.Light,
}

// Per-frame cached light query during active GPU frames (`gfx.frame_index > 0`),
// collapsing 7-10 redundant `lights(world)` pool scans per frame into 1 while staying
// completely uncached in headless unit tests (`gfx.frame_index == 0`).
scene_collect_lights_cached :: proc() -> (lights_slice: []gfx.Light, ambient: f32) {
	w := ctx_world()
	if w == nil do return nil, 0.0
	if gfx.device() != nil && gfx.frame_index > 0 {
		if _frame_light_cache.frame_idx == gfx.frame_index && _frame_light_cache.world_ptr == rawptr(w) {
			return _frame_light_cache.buf[:_frame_light_cache.count], _frame_light_cache.ambient
		}
		n, amb := scene_collect_lights(_frame_light_cache.buf[:])
		_frame_light_cache.frame_idx = gfx.frame_index
		_frame_light_cache.world_ptr = rawptr(w)
		_frame_light_cache.count     = n
		_frame_light_cache.ambient   = amb
		return _frame_light_cache.buf[:n], amb
	}
	tmp := make([]gfx.Light, gfx.MAX_LIGHTS, context.temp_allocator)
	n, amb := scene_collect_lights(tmp)
	return tmp[:n], amb
}

// Returns the view-space unit direction pointing TOWARD the primary directional light for SSCS.
render_primary_directional_light_view_dir :: proc(view_mat: matrix[4, 4]f32) -> (dir_vs: [3]f32, ok: bool) {
	ls, _ := scene_collect_lights_cached()
	world_dir := [3]f32{}
	found := false
	for l in ls {
		if l.kind == .Directional {
			world_dir = -l.direction
			found = true
			break
		}
	}
	if !found && render_effective_scene_lighting_mode() == .FakeLight {
		world_dir = -render_fake_studio_light().direction
		found = true
	}
	if !found do return {}, false
	v4 := view_mat * [4]f32{world_dir.x, world_dir.y, world_dir.z, 0.0}
	v3 := [3]f32{v4.x, v4.y, v4.z}
	if linalg.length2(v3) < 1e-8 do return {}, false
	return linalg.normalize0(v3), true
}

// Scene-view lighting override modes (`Game` views ignore this and always render true `Lit`).
Scene_Lighting_Mode :: enum u8 {
	Lit,       // Real-time scene lighting (0 lights = true pitch black)
	Unlit,     // Flat full-bright ambient (`ambient = 1.0`, 0 lights)
	FakeLight, // Studio angled directional light casting 3-cascade CSM shadows (`ambient = 0.35`)
}

// Active editor Scene View lighting mode. Also mirrors `render_scene_unlit_override`
// so existing callers and tests reading or toggling that boolean keep working.
render_scene_lighting_mode: Scene_Lighting_Mode = .Lit

// When true, the editor Scene View overrides lighting with flat full-bright ambient
// (`ambient = 1.0`, 0 directional/point/spot lights). Game views ignore this flag.
render_scene_unlit_override: bool

render_set_scene_lighting_mode :: proc(mode: Scene_Lighting_Mode) {
	render_scene_lighting_mode  = mode
	render_scene_unlit_override = (mode == .Unlit)
}

render_effective_scene_lighting_mode :: proc() -> Scene_Lighting_Mode {
	if render_scene_unlit_override do return .Unlit
	if render_scene_lighting_mode == .Unlit do return .Lit
	return render_scene_lighting_mode
}

// Studio fake directional key light used by `Scene_Lighting_Mode.FakeLight`.
Fake_Light_Settings :: struct {
	azimuth_deg:   f32,  // -180..180 yaw around Y
	elevation_deg: f32,  // 5..89 pitch above horizon
	intensity:     f32,  // default 1.0
	ambient:       f32,  // default 0.35
	cast_shadows:  bool, // default true
	follow_camera: bool, // default false
}

fake_light_settings := Fake_Light_Settings{
	azimuth_deg   = -141.34,
	elevation_deg = 57.38,
	intensity     = 1.0,
	ambient       = 0.35,
	cast_shadows  = true,
	follow_camera = false,
}

@(private = "file")
_fake_light_cam_fwd: [3]f32 = {0.4, -0.5, -0.7}

render_reset_fake_light_settings :: proc() {
	fake_light_settings = Fake_Light_Settings{
		azimuth_deg   = -141.34,
		elevation_deg = 57.38,
		intensity     = 1.0,
		ambient       = 0.35,
		cast_shadows  = true,
		follow_camera = false,
	}
}

render_set_scene_camera_forward :: proc(fwd: [3]f32) {
	if linalg.length2(fwd) > 1e-6 {
		_fake_light_cam_fwd = linalg.normalize0(fwd)
	}
}

render_fake_light_direction :: proc() -> [3]f32 {
	if fake_light_settings.follow_camera {
		d := linalg.normalize0(_fake_light_cam_fwd + [3]f32{0, -0.25, 0})
		if linalg.length2(d) > 1e-6 do return d
	}
	az := math.to_radians(fake_light_settings.azimuth_deg)
	el := math.to_radians(clamp(fake_light_settings.elevation_deg, 5.0, 89.0))
	ce := math.cos(el)
	d := [3]f32{-ce * math.cos(az), -math.sin(el), -ce * math.sin(az)}
	return linalg.length2(d) > 1e-6 ? linalg.normalize0(d) : linalg.normalize([3]f32{-0.5, -1.0, -0.4})
}

render_fake_studio_light :: proc() -> gfx.Light {
	sh := fake_light_settings.cast_shadows
	return gfx.Light{
		kind            = .Directional,
		direction       = render_fake_light_direction(),
		color           = {1, 1, 1},
		intensity       = clamp(fake_light_settings.intensity, 0.05, 8.0),
		cast_shadows    = sh,
		shadow_strength = sh ? clamp(graphics_settings.default_shadow_strength, 0.0, 1.0) : 0.0,
		shadow_bias     = 0.0015,
	}
}

// Resolves per-view lighting before draw submission:
//   - Preview views keep their explicit temporary headlight / default light.
//   - SceneView + `unlit_override` forces flat `ambient = 1.0` with 0 lights.
//   - Lit SceneView and Game views use collected scene lights or true pitch black (`ambient = 0.0`) when 0 lights exist.
render_resolve_view_lighting :: proc(kind: View_Kind, scene_light_count: int, scene_ambient: f32, unlit_override: bool) -> (apply_lights: bool, use_count: int, out_ambient: f32) {
	mode: Scene_Lighting_Mode = unlit_override ? .Unlit : .Lit
	apply, count, amb, _ := render_resolve_view_lighting_mode(kind, scene_light_count, scene_ambient, mode)
	return apply, count, amb
}

render_resolve_view_lighting_mode :: proc(kind: View_Kind, scene_light_count: int, scene_ambient: f32, mode: Scene_Lighting_Mode) -> (apply_lights: bool, use_count: int, out_ambient: f32, use_fake_light: bool) {
	if kind == .Preview do return false, 0, 0.0, false
	if kind == .SceneView {
		switch mode {
		case .Lit:
			// Fall through to true scene lighting below.
		case .Unlit:
			return true, 0, 1.0, false
		case .FakeLight:
			return true, 1, clamp(fake_light_settings.ambient, 0.0, 1.0), true
		}
	}
	if scene_light_count > 0 do return true, scene_light_count, scene_ambient, false
	return true, 0, 0.0, false
}

// Enabled Lights drive the pass's lit-shader uniforms; without any, Lit SceneView
// and Game views render true pitch black (0 lights, 0.0 ambient).
_apply_scene_light :: proc(kind: View_Kind) {
	ls, ambient := scene_collect_lights_cached()
	n := len(ls)
	mode := render_effective_scene_lighting_mode()
	apply, use_n, out_amb, use_fake := render_resolve_view_lighting_mode(kind, n, ambient, mode)
	if !apply do return
	if use_fake {
		fl := [1]gfx.Light{render_fake_studio_light()}
		gfx.set_lights(fl[:], out_amb)
	} else if use_n > 0 {
		gfx.set_lights(ls[:use_n], out_amb)
	} else {
		gfx.set_lights(nil, out_amb)
	}
}

@(private = "file")
@(thread_local)
_sort_cam_pos: [3]f32

@(private = "file")
@(thread_local)
_sort_cmds_ref: []Render_Command

_Cmd_Sort_Slot :: struct {
	mat0:    u128,
	mesh:    u128,
	dist_sq: f32,
	part:    i32,
	idx:     u32,
	is_mesh: bool,
}

// Sorts render commands: opaque meshes first (grouped by first material GUID
// and ordered front-to-back by distance squared to reduce overdraw), then quads
// by deterministic back-to-front sort keys. For >= 16 commands, sorts compact key
// slots in L1/L2 cache instead of swapping full 160+ byte Render_Command values.
render_sort_commands :: proc(commands: []Render_Command, cam_pos: [3]f32) {
	n := len(commands)
	if n < 2 do return
	if n < 16 {
		_sort_cam_pos = cam_pos
		slice.sort_by(commands, proc(a, b: Render_Command) -> bool {
			am, a_mesh := a.variant.(Draw_Mesh)
			bm, b_mesh := b.variant.(Draw_Mesh)
			if a_mesh != b_mesh do return a_mesh
			if a_mesh {
				ak: u128 = len(am.materials) > 0 ? transmute(u128)am.materials[0] : 0
				bk: u128 = len(bm.materials) > 0 ? transmute(u128)bm.materials[0] : 0
				if ak != bk do return ak < bk
				amk := transmute(u128)am.mesh
				bmk := transmute(u128)bm.mesh
				if amk != bmk do return amk < bmk
				if am.part != bm.part do return am.part < bm.part
				ap := _draw_mesh_sort_center(am) - _sort_cam_pos
				bp := _draw_mesh_sort_center(bm) - _sort_cam_pos
				return (ap.x*ap.x + ap.y*ap.y + ap.z*ap.z) < (bp.x*bp.x + bp.y*bp.y + bp.z*bp.z)
			}
			return sort_key_less(a.key, b.key)
		})
		return
	}

	slots := make([]_Cmd_Sort_Slot, n, context.temp_allocator)
	if n >= 48 && job_system_worker_count() > 1 {
		_Sort_Slot_Build_Ctx :: struct {
			commands: []Render_Command,
			slots:    []_Cmd_Sort_Slot,
			cam_pos:  [3]f32,
		}
		sctx := _Sort_Slot_Build_Ctx{
			commands = commands,
			slots    = slots,
			cam_pos  = cam_pos,
		}
		job_parallel_for(n, 16, proc(start_idx, end_idx: int, ud: rawptr) {
			ctx := (^_Sort_Slot_Build_Ctx)(ud)
			for i in start_idx ..< end_idx {
				cmd := &ctx.commands[i]
				s := &ctx.slots[i]
				s.idx = u32(i)
				if dm, is_mesh := cmd.variant.(Draw_Mesh); is_mesh {
					s.is_mesh = true
					s.mat0 = len(dm.materials) > 0 ? transmute(u128)dm.materials[0] : 0
					s.mesh = transmute(u128)dm.mesh
					s.part = dm.part
					dp := _draw_mesh_sort_center(dm) - ctx.cam_pos
					s.dist_sq = dp.x*dp.x + dp.y*dp.y + dp.z*dp.z
				}
			}
		}, &sctx)
	} else {
		for &cmd, i in commands {
			s := &slots[i]
			s.idx = u32(i)
			if dm, is_mesh := cmd.variant.(Draw_Mesh); is_mesh {
				s.is_mesh = true
				s.mat0 = len(dm.materials) > 0 ? transmute(u128)dm.materials[0] : 0
				s.mesh = transmute(u128)dm.mesh
				s.part = dm.part
				dp := _draw_mesh_sort_center(dm) - cam_pos
				s.dist_sq = dp.x*dp.x + dp.y*dp.y + dp.z*dp.z
			}
		}
	}

	_sort_cmds_ref = commands
	slice.sort_by(slots, proc(a, b: _Cmd_Sort_Slot) -> bool {
		if a.is_mesh != b.is_mesh do return a.is_mesh
		if a.is_mesh {
			if a.mat0 != b.mat0 do return a.mat0 < b.mat0
			if a.mesh != b.mesh do return a.mesh < b.mesh
			if a.part != b.part do return a.part < b.part
			return a.dist_sq < b.dist_sq
		}
		return sort_key_less(_sort_cmds_ref[a.idx].key, _sort_cmds_ref[b.idx].key)
	})
	_sort_cmds_ref = nil

	already_sorted := true
	for &s, out_i in slots {
		if int(s.idx) != out_i {
			already_sorted = false
			break
		}
	}
	if already_sorted do return

	orig := make([]Render_Command, n, context.temp_allocator)
	copy(orig, commands)
	for &s, out_i in slots {
		commands[out_i] = orig[s.idx]
	}
}

render_execute :: proc(view: Render_View, commands: []Render_Command, render_shadows: bool = true) {
	_render_execute_internal(view, commands, render_shadows, apply_lights = true, viewport = nil)
}

// Executes pre-filtered probe face commands without re-collecting lights unless `apply_lights` is true,
// optionally scoping the draws to a sub-viewport inside an active multi-face strip pass.
render_execute_probe_face :: proc(view: Render_View, commands: []Render_Command, apply_lights: bool = false, viewport: Maybe([4]f32) = nil) {
	_render_execute_internal(view, commands, render_shadows = false, apply_lights = apply_lights, viewport = viewport)
}

@(private = "file")
_render_execute_internal :: proc(
	view: Render_View,
	commands: []Render_Command,
	render_shadows: bool,
	apply_lights: bool,
	viewport: Maybe([4]f32),
) {
	// A command without its owner is a collector's bug: the editor could
	// neither pick nor outline what it draws.
	for c in commands do assert(c.owner != {}, "render_execute: a render command names no owner (its collector must set Render_Command.owner)")
	if apply_lights {
		_apply_scene_light(view.kind)
	}
	render_sort_commands(commands, view.cam_pos)

	if vp, has_vp := viewport.?; has_vp {
		gfx.set_view_proj_viewport(view.view_proj, view.cam_pos, vp.x, vp.y, vp.z, vp.w)
	} else {
		gfx.set_view_proj(view.view_proj, view.cam_pos)
	}

	// One resolve per material guid: equal-material quads then share the
	// SAME packed property slice, which is what lets their draws merge in
	// the gfx batch (material compares by pointer).
	Quad_Mat :: struct {
		shader:     string,
		color:      [4]f32,
		data:       []u8,
		extra:      []^gfx.Texture, // sampler bindings 1+ (binding 0 is the quad's own texture)
		blend_mode: Material_Blend_Mode,
	}
	quad_mats_init := false
	quad_mats: map[Asset_GUID]Quad_Mat
	Mesh_Mat :: struct {
		shader:       string,
		gpu_tex:      ^gfx.Texture,
		color:        [4]f32,
		mat_data:     []u8,
		extra_tex:    []^gfx.Texture,
		double_sided: bool,
		blend_mode:   Material_Blend_Mode,
		alpha_cutoff: f32,
	}
	Trans_Mesh_Draw :: struct {
		gpu:           gfx.Mesh,
		model:         matrix[4, 4]f32,
		first_index:   u32,
		index_count:   u32,
		bounds_center: [3]f32,
		bounds_radius: f32,
		dist_sq:       f32,
		mm:            Mesh_Mat,
	}
	mesh_mats := make(map[Asset_GUID]Mesh_Mat, 64, context.temp_allocator)
	trans_meshes: [dynamic]Trans_Mesh_Draw
	trans_flushed := false
	last_mesh_key: Mesh_Key
	last_mesh: ^Mesh
	has_last_mesh := false
	last_mat_guid: Asset_GUID
	last_mm: Mesh_Mat
	has_last_mm := false

	flush_transparent_meshes :: proc(list: ^[dynamic]Trans_Mesh_Draw) {
		if len(list^) == 0 do return
		if len(list^) > 1 {
			slice.sort_by(list^[:], proc(a, b: Trans_Mesh_Draw) -> bool {
				return a.dist_sq > b.dist_sq // Back-to-front camera-distance sort for translucent/additive meshes
			})
		}
		for &tm in list^ {
			gfx.draw_mesh(
				tm.gpu, tm.mm.gpu_tex, tm.model, tm.mm.color, tm.mm.shader,
				tm.first_index, tm.index_count, tm.mm.mat_data, tm.mm.extra_tex,
				no_shadow = true, bounds_center = tm.bounds_center, bounds_radius = tm.bounds_radius,
				double_sided = tm.mm.double_sided, blend_mode = tm.mm.blend_mode,
			)
		}
		clear(list)
	}

	Opaque_Inst_Key :: struct {
		gpu:            gfx.Mesh,
		first_index:    u32,
		index_count:    u32,
		mat_guid:       Asset_GUID,
		double_sided:   bool,
		negative_scale: bool,
	}
	Opaque_Inst_Run :: struct {
		active:        bool,
		key:           Opaque_Inst_Key,
		mm:            Mesh_Mat,
		no_shadow:     bool,
		bounds_center: [3]f32,
		bounds_radius: f32,
		items:         [dynamic]gfx.Mesh_Instance,
	}
	inst_run := Opaque_Inst_Run{
		items = make([dynamic]gfx.Mesh_Instance, 0, 16, context.temp_allocator),
	}
	flush_instanced_run :: proc(run: ^Opaque_Inst_Run) {
		if !run.active || len(run.items) == 0 {
			run.active = false
			clear(&run.items)
			return
		}
		if len(run.items) == 1 {
			it := run.items[0]
			gfx.draw_mesh(
				run.key.gpu, run.mm.gpu_tex, it.model, it.color, run.mm.shader,
				run.key.first_index, run.key.index_count, run.mm.mat_data, run.mm.extra_tex,
				no_shadow = run.no_shadow, bounds_center = run.bounds_center, bounds_radius = run.bounds_radius,
				double_sided = run.mm.double_sided, blend_mode = run.mm.blend_mode,
			)
		} else {
			gfx.draw_mesh_instanced(
				run.key.gpu, run.mm.gpu_tex, run.items[:], run.mm.shader,
				run.key.first_index, run.key.index_count, run.mm.mat_data, run.mm.extra_tex,
				double_sided = run.mm.double_sided, negative_scale = run.key.negative_scale,
			)
		}
		run.active = false
		clear(&run.items)
	}

	for &cmd in commands {
		switch d in cmd.variant {
		case Draw_Quad:
			flush_instanced_run(&inst_run)
			if !trans_flushed {
				flush_transparent_meshes(&trans_meshes)
				trans_flushed = true
			}
			tex_gfx: ^gfx.Texture = nil
			if !d.untextured {
				tex, ok := texture_load(d.texture)
				if !ok do continue
				tex_gfx = tex.gfx
			}
			if !quad_mats_init {
				quad_mats = make(map[Asset_GUID]Quad_Mat, 16, context.temp_allocator)
				quad_mats_init = true
			}
			sm, cached := quad_mats[d.material]
			if !cached {
				shader, _, mcolor, mdata, mextra, _, mblend, _ := _resolve_material_ex(d.material) // material texture ignored: quads use their own
				sm = Quad_Mat{shader = shader, color = mcolor, data = mdata, extra = mextra, blend_mode = mblend}
				quad_mats[d.material] = sm
			}
			// Quad facing for lighting shaders (quads are transform-
			// oriented, not billboards).
			normal := linalg.normalize0(linalg.cross(d.corners[1] - d.corners[0], d.corners[3] - d.corners[0]))
			eff_shader := sm.shader
			if d.is_ui_overlay && (eff_shader == "" || eff_shader == gfx.DEFAULT_SHADER) {
				eff_shader = "ui_overlay"
			}
			if d.has_corner_colors {
				cc := [4][4]f32{
					d.corner_colors[0] * sm.color,
					d.corner_colors[1] * sm.color,
					d.corner_colors[2] * sm.color,
					d.corner_colors[3] * sm.color,
				}
				gfx.draw_quad_colors(d.corners, d.uvs, cc, tex_gfx, eff_shader, sm.data, normal, sm.extra, blend_mode = sm.blend_mode, ui_overlay = d.is_ui_overlay, has_scissor = d.has_scissor, scissor_rect = d.scissor_rect)
			} else {
				gfx.draw_quad(d.corners, d.uvs, d.color * sm.color, tex_gfx, eff_shader, sm.data, normal, sm.extra, blend_mode = sm.blend_mode, ui_overlay = d.is_ui_overlay, has_scissor = d.has_scissor, scissor_rect = d.scissor_rect)
			}
		case Draw_Mesh:
			mkey := Mesh_Key{d.mesh, d.part}
			mesh: ^Mesh
			ok: bool
			if has_last_mesh && mkey == last_mesh_key {
				mesh = last_mesh
				ok = true
			} else {
				mesh, ok = mesh_load(d.mesh, d.part)
				if ok {
					last_mesh_key = mkey
					last_mesh = mesh
					has_last_mesh = true
				} else {
					has_last_mesh = false
				}
			}
			if !ok do continue
			gpu := d.skinned != nil ? d.skinned^ : mesh.gpu
			bounds_center: [3]f32
			bounds_radius: f32
			if d.has_world_bounds {
				bounds_center = (d.world_bounds_min + d.world_bounds_max) * 0.5
				bounds_radius = linalg.length((d.world_bounds_max - d.world_bounds_min) * 0.5) * 1.05
			} else if mesh.aabb_min != mesh.aabb_max {
				local_center := (mesh.aabb_min + mesh.aabb_max) * 0.5
				local_half := (mesh.aabb_max - mesh.aabb_min) * 0.5
				wc := d.model * [4]f32{local_center.x, local_center.y, local_center.z, 1.0}
				bounds_center = wc.xyz
				sx := abs(d.model[0, 0]) * local_half.x + abs(d.model[0, 1]) * local_half.y + abs(d.model[0, 2]) * local_half.z
				sy := abs(d.model[1, 0]) * local_half.x + abs(d.model[1, 1]) * local_half.y + abs(d.model[1, 2]) * local_half.z
				sz := abs(d.model[2, 0]) * local_half.x + abs(d.model[2, 1]) * local_half.y + abs(d.model[2, 2]) * local_half.z
				bounds_radius = math.sqrt(sx * sx + sy * sy + sz * sz) * (d.skinned != nil ? 2.5 : 1.05)
			}
			for sub, i in mesh.submeshes {
				if sub.index_count == 0 do continue
				if d.unlit_heatmap {
					flush_instanced_run(&inst_run)
					// Weight Heatmap / Inspection mode:
					// Draw unlit with white texture so vertex heat colors (Red = 1.0, Yellow = 0.75, Green = 0.5, Blue = 0.25)
					// display at 100% full, vibrant brightness without being darkened by scene shadows, ambient falloff, or material textures!
					gfx.draw_mesh(gpu, nil, d.model, {1, 1, 1, 1}, "", sub.first_index, sub.index_count, no_shadow = true, bounds_center = bounds_center, bounds_radius = bounds_radius, double_sided = true)
				} else {
					mat_guid: Asset_GUID
					if i < len(d.materials) do mat_guid = d.materials[i]
					mm: Mesh_Mat
					if has_last_mm && mat_guid == last_mat_guid {
						mm = last_mm
					} else {
						cached: bool
						mm, cached = mesh_mats[mat_guid]
						if !cached {
							shader, gpu_tex, color, mat_data, extra_tex, double_sided, blend_mode, alpha_cutoff := _resolve_material_ex(mat_guid, .Lit)
							mm = Mesh_Mat{
								shader       = shader,
								gpu_tex      = gpu_tex,
								color        = color,
								mat_data     = mat_data,
								extra_tex    = extra_tex,
								double_sided = double_sided,
								blend_mode   = blend_mode,
								alpha_cutoff = alpha_cutoff,
							}
							mesh_mats[mat_guid] = mm
						}
						last_mat_guid = mat_guid
						last_mm = mm
						has_last_mm = true
					}
					is_transparent := mm.blend_mode == .Alpha_Blend || mm.blend_mode == .Additive || (mm.blend_mode == .Opaque && mm.color.a < 0.999)
					if is_transparent {
						if trans_meshes == nil {
							trans_meshes = make([dynamic]Trans_Mesh_Draw, 0, 16, context.temp_allocator)
						}
						ref_pos := bounds_radius > 0 ? bounds_center : [3]f32{d.model[0, 3], d.model[1, 3], d.model[2, 3]}
						dp := ref_pos - view.cam_pos
						append(&trans_meshes, Trans_Mesh_Draw{
							gpu           = gpu,
							model         = d.model,
							first_index   = sub.first_index,
							index_count   = sub.index_count,
							bounds_center = bounds_center,
							bounds_radius = bounds_radius,
							dist_sq       = dp.x * dp.x + dp.y * dp.y + dp.z * dp.z,
							mm            = mm,
						})
					} else if d.skinned == nil {
						// Coalesce consecutive identical static opaque (mesh, submesh, material, cull) draws into 1 GPU instanced call.
						neg_scale := !mm.double_sided && gfx.model_has_negative_scale(d.model)
						ikey := Opaque_Inst_Key{
							gpu            = gpu,
							first_index    = sub.first_index,
							index_count    = sub.index_count,
							mat_guid       = mat_guid,
							double_sided   = mm.double_sided,
							negative_scale = neg_scale,
						}
						if inst_run.active && inst_run.key == ikey {
							append(&inst_run.items, gfx.Mesh_Instance{model = d.model, color = mm.color})
						} else {
							flush_instanced_run(&inst_run)
							inst_run.active        = true
							inst_run.key           = ikey
							inst_run.mm            = mm
							inst_run.no_shadow     = d.no_shadow
							inst_run.bounds_center = bounds_center
							inst_run.bounds_radius = bounds_radius
							append(&inst_run.items, gfx.Mesh_Instance{model = d.model, color = mm.color})
						}
					} else {
						flush_instanced_run(&inst_run)
						gfx.draw_mesh(gpu, mm.gpu_tex, d.model, mm.color, mm.shader, sub.first_index, sub.index_count, mm.mat_data, mm.extra_tex, no_shadow = d.no_shadow, bounds_center = bounds_center, bounds_radius = bounds_radius, double_sided = mm.double_sided, blend_mode = mm.blend_mode)
					}
				}
			}
			if d.wire_mesh != nil && d.wire_mesh.index_count > 0 && d.wire_color.a > 0.001 {
				flush_instanced_run(&inst_run)
				gfx.draw_mesh_lines(d.wire_mesh^, d.model, d.wire_color)
			}
		}
	}
	flush_instanced_run(&inst_run)
	if !trans_flushed {
		flush_transparent_meshes(&trans_meshes)
	}
	water_surfaces_render_view(view)
	for hi in 0 ..< _render_overlay_hook_count {
		if fn := _render_overlay_hooks[hi]; fn != nil {
			fn(view)
		}
	}
	if render_shadows && gfx.command_buffer() != nil {
		render_submit_shadow_casters(view.kind, view.cam_pos)
		cam_fwd := linalg.normalize0([3]f32{-view.view[2, 0], -view.view[2, 1], -view.view[2, 2]})
		gfx.shadow_render_pass(view.cam_pos, cam_fwd)
	}
}

render_view_has_shadow_casters :: proc(kind: View_Kind) -> bool {
	ls, ambient := scene_collect_lights_cached()
	mode := render_effective_scene_lighting_mode()
	apply, use_n, _, use_fake := render_resolve_view_lighting_mode(kind, len(ls), ambient, mode)
	if !apply do return false
	if use_fake {
		return render_fake_studio_light().cast_shadows
	}
	for i in 0 ..< use_n {
		if ls[i].cast_shadows do return true
	}
	return false
}

// Collects all shadow-casting meshes and CSG chunks 360 degrees around `cam_pos`
// (without camera frustum culling) so walls/roofs behind the camera still block light.
render_submit_shadow_casters :: proc(view_kind: View_Kind, cam_pos: [3]f32) {
	if ctx_world() == nil || gfx.command_buffer() == nil do return
	if !render_view_has_shadow_casters(view_kind) do return
	shadow_cmds := make([dynamic]Render_Command, 0, 64, context.temp_allocator)
	render_collect_probe_meshes(view_kind, &shadow_cmds)
	max_r := gfx.SHADOW_CASCADE_SPLITS[2] + 64.0
	Mesh_Key :: struct {
		guid: Asset_GUID,
		part: i32,
	}
	has_last_mesh := false
	last_mesh_key: Mesh_Key
	last_mesh: ^Mesh
	Shadow_Mat_Info :: struct {
		double_sided: bool,
		skip_shadow:  bool,
		alpha_tex:    ^gfx.Texture,
		alpha_cutoff: f32,
		color_alpha:  f32,
	}
	mat_shadow_cache := make(map[Asset_GUID]Shadow_Mat_Info, 32, context.temp_allocator)

	for &cmd in shadow_cmds {
		dm, is_mesh := cmd.variant.(Draw_Mesh)
		if !is_mesh || dm.no_shadow do continue
		mkey := Mesh_Key{dm.mesh, dm.part}
		mesh: ^Mesh
		mok: bool
		if has_last_mesh && mkey == last_mesh_key {
			mesh = last_mesh
			mok = true
		} else {
			mesh, mok = mesh_load(dm.mesh, dm.part)
			if mok {
				last_mesh_key = mkey
				last_mesh = mesh
				has_last_mesh = true
			} else {
				has_last_mesh = false
			}
		}
		if !mok do continue
		gpu := dm.skinned != nil ? dm.skinned^ : mesh.gpu
		if gpu.vbuf == nil || gpu.ibuf == nil || gpu.index_count == 0 do continue

		bounds_center: [3]f32
		bounds_radius: f32
		has_bounds := false
		if dm.has_world_bounds {
			bounds_center = (dm.world_bounds_min + dm.world_bounds_max) * 0.5
			bounds_radius = linalg.length((dm.world_bounds_max - dm.world_bounds_min) * 0.5) * 1.05
			has_bounds = true
		} else if mesh.aabb_min != mesh.aabb_max {
			local_center := (mesh.aabb_min + mesh.aabb_max) * 0.5
			local_half := (mesh.aabb_max - mesh.aabb_min) * 0.5
			wc := dm.model * [4]f32{local_center.x, local_center.y, local_center.z, 1.0}
			bounds_center = wc.xyz
			sx := abs(dm.model[0, 0]) * local_half.x + abs(dm.model[0, 1]) * local_half.y + abs(dm.model[0, 2]) * local_half.z
			sy := abs(dm.model[1, 0]) * local_half.x + abs(dm.model[1, 1]) * local_half.y + abs(dm.model[1, 2]) * local_half.z
			sz := abs(dm.model[2, 0]) * local_half.x + abs(dm.model[2, 1]) * local_half.y + abs(dm.model[2, 2]) * local_half.z
			bounds_radius = math.sqrt(sx * sx + sy * sy + sz * sz) * (dm.skinned != nil ? 2.5 : 1.05)
			has_bounds = true
		}
		if has_bounds {
			delta := bounds_center - cam_pos
			limit := max_r + bounds_radius
			if linalg.dot(delta, delta) > limit * limit do continue
		}
		for sub, si in mesh.submeshes {
			if sub.index_count == 0 do continue
			sinfo := Shadow_Mat_Info{color_alpha = 1.0}
			if si < len(dm.materials) && dm.materials[si] != {} {
				mguid := dm.materials[si]
				if cached_si, found := mat_shadow_cache[mguid]; found {
					sinfo = cached_si
				} else {
					if mat, ok := material_load(mguid); ok {
						sinfo.double_sided = mat.double_sided
						sinfo.color_alpha  = mat.color.a
						sinfo.skip_shadow  = mat.blend_mode == .Alpha_Blend || mat.blend_mode == .Additive || (mat.blend_mode == .Opaque && mat.color.a < 0.999)
						if !sinfo.skip_shadow && (mat.shader != .Unlit || mat.custom_shader != {}) {
							eff_cut := material_effective_alpha_cutoff(mat^)
							if eff_cut > 0.001 {
								sinfo.alpha_cutoff = eff_cut
								if mat.texture != {} {
									if t, tok := texture_load(mat.texture); tok {
										sinfo.alpha_tex = t.gfx
									}
								}
							}
						}
					}
					mat_shadow_cache[mguid] = sinfo
				}
			}
			if sinfo.skip_shadow do continue
			gfx.draw_shadow_caster(gpu, dm.model, sub.first_index, sub.index_count, bounds_center, bounds_radius, sinfo.double_sided, sinfo.alpha_tex, sinfo.alpha_cutoff, sinfo.color_alpha)
		}
	}
}

// In-app debug drawing (collider wireframes etc): when on, the app loop runs
// the DebugDraw phase (@(phase={key=DebugDraw, mode=App}) subscribers) inside
// the open world pass. Toggled with F3.
debug_draw_enabled: bool

// Renders ALL enabled cameras ascending by Camera.order into `target`
// (nil = swapchain). Begins the pass — cleared by the lowest-order camera's
// clear_color, black when no camera — and LEAVES IT OPEN so the caller can
// draw overlays (demo menu, editor grid) before gfx.pass_end().
// Returns false only when no pass could begin (window minimized).
render_world_cameras :: proc(target: ^gfx.Render_Target = nil) -> bool {
	world := ctx_world()
	cams := make([dynamic]^Camera, 0, 8, context.temp_allocator)
	it := pool_iterator(cameras(world))
	for cam, _ in pool_next(&it) {
		if !cam.enabled do continue
		if !transform_active_in_hierarchy(cam.owner) do continue
		append(&cams, cam)
	}
	slice.sort_by(cams[:], proc(a, b: ^Camera) -> bool {
		return a.order < b.order
	})

	clear_color := [4]f32{0, 0, 0, 1}
	if len(cams) > 0 do clear_color = cams[0].clear_color

	primary_cam_fwd := [3]f32{0, 0, -1}
	if len(cams) > 0 {
		primary_tw := transform_world(Transform_Handle(cams[0].owner))
		rot := quat_to_matrix3(primary_tw.rotation)
		primary_cam_fwd = linalg.normalize0([3]f32{-rot[0, 2], -rot[1, 2], -rot[2, 2]})
		world_sdf_update(primary_tw.position, .Game)
		reflection_probes_step_and_capture(primary_tw.position, .Game, primary_cam_fwd, gfx.delta_time())
	}

	width, height: f32
	if target != nil {
		gfx.pass_begin_target(target, clear_color)
		width, height = f32(target.width), f32(target.height)
	} else {
		if !gfx.pass_begin_swapchain(clear_color) do return false
		ps := gfx.pixel_size()
		width, height = f32(max(ps.x, 1)), f32(max(ps.y, 1))
	}
	if len(cams) > 0 {
		pfx := camera_post_fx_config(cams[0])
		primary_view := camera_render_view(cams[0], width, height)
		pfx.proj = primary_view.proj
		if abs(linalg.determinant(primary_view.proj)) > 1e-12 {
			pfx.inv_proj = linalg.inverse(primary_view.proj)
			pfx.has_inv_proj = true
		}
		pfx.view_proj = primary_view.view_proj
		if abs(linalg.determinant(primary_view.view)) > 1e-12 {
			pfx.inv_view = linalg.inverse(primary_view.view)
			pfx.has_world_xform = true
		}
		pfx.cam_pos = primary_view.cam_pos
		if pfx.lumen_mode != 0 {
			emit_dyn := make([dynamic]gfx.Lumen_Emitter, 0, gfx.LUMEN_MAX_EMITTERS, context.temp_allocator)
			lumen_collect_dynamic_emitters(primary_view.cam_pos, &emit_dyn)
			n_emit := min(len(emit_dyn), gfx.LUMEN_MAX_EMITTERS)
			for ei in 0 ..< n_emit {
				pfx.emitters[ei] = emit_dyn[ei]
			}
			pfx.emitter_count = i32(n_emit)
		}
		if ldir_vs, has_ldir := render_primary_directional_light_view_dir(primary_view.view); has_ldir {
			pfx.key_light_view_dir = ldir_vs
			pfx.has_key_light = true
		}
		gfx.set_post_fx(pfx)
	} else {
		gfx.set_post_fx(gfx.POST_FX_DEFAULT)
	}
	canvas_set_game_viewport({width, height}) // the canvas tree measures against the game viewport

	primary_cam_pos := [3]f32{}
	for cam, ci in cams {
		view := camera_render_view(cam, width, height)
		if ci == 0 do primary_cam_pos = view.cam_pos
		commands := make([dynamic]Render_Command, 0, 64, context.temp_allocator)
		render_collect_commands(view, &commands)
		render_execute(view, commands[:], render_shadows = false)
	}
	if len(cams) > 0 && gfx.command_buffer() != nil {
		render_submit_shadow_casters(.Game, primary_cam_pos)
		gfx.shadow_render_pass(primary_cam_pos, primary_cam_fwd)
	}
	return true
}
