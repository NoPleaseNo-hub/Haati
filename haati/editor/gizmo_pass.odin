package editor

// The editor's gizmo pass (docs/Gizmos.md): once per frame, after the sim tick
// and the preview pose, before any view renders. It records what the scene
// and game views then draw:
//
// - The selection outline, the selection's @(on_scene_handles) procs and the
//   transform gizmo, into .Tools, while the scene view is on screen. They run
//   before the gizmo hooks, so an edit shows in this frame's gizmos and
//   render. The draw order does not depend on it:
//   .Tools always draws over .Editor.
// - Every @(on_draw_gizmos) proc, once per view that shows gizmos (its
//   Gizmos toggle, gizmo_settings.odin): into .Editor with the scene camera,
//   into .Editor_Game with the game camera. Pixel sizes and camera-facing
//   parts fit each view, and the game view has gizmos with the scene view
//   closed. With both views showing gizmos the procs run twice a frame. The
//   gizmo settings apply per component type.

import "menu"
import "../engine"
import gfx "../engine/gfx"
import im "haati:external/odin-imgui"
import "haati:editor/handles"
import "haati:engine/gizmos"
import hooks "haati:editor/plugin_hooks"

// The gfx frame the scene/game views last rendered/were visible in, and their image sizes then.
_scene_rendered_frame: u64
_scene_visible_frame:  u64
_scene_view_size:      [2]f32
_scene_rt_size:        [2]i32
_game_visible_frame:   u64
_game_view_size:       [2]f32

editor_any_3d_viewport_visible :: proc() -> bool {
	scene_vis := menu.show_scene && _scene_visible_frame > 0 && _scene_visible_frame + 1 >= gfx.frame_index && _scene_view_size.x > 0 && _scene_view_size.y > 0
	game_vis  := menu.show_game && _game_visible_frame > 0 && _game_visible_frame + 1 >= gfx.frame_index && _game_view_size.x > 0 && _game_view_size.y > 0
	return scene_vis || game_vis
}

editor_any_3d_viewport_focused :: proc() -> bool {
	scene_foc := menu.show_scene && (scene_view_focused || scene_view_hovered)
	game_foc  := menu.show_game && (game_view_focused || game_window_focused || _game_view_hovered)
	return scene_foc || game_foc
}

gizmo_pass :: proc() {
	sel_scene_prune()
	scene_live := menu.show_scene && _scene_visible_frame > 0 && _scene_visible_frame + 1 == gfx.frame_index && _scene_view_size.x > 0 && _scene_view_size.y > 0
	game_live  := menu.show_game && game_gizmos && _game_visible_frame > 0 && _game_visible_frame + 1 == gfx.frame_index && _game_view_size.x > 0 && _game_view_size.y > 0
	if !scene_live && !game_live do return

	if scene_live {
		// The camera's focus animation (F) steps first, so the handles and
		// the render see the same camera.
		_update_frame_tween(im.GetIO().DeltaTime)
		rt_w := _scene_rt_size.x > 0 ? _scene_rt_size.x : i32(_scene_view_size.x)
		rt_h := _scene_rt_size.y > 0 ? _scene_rt_size.y : i32(_scene_view_size.y)
		if !scene_view_should_render_rt(rt_w, rt_h) {
			scene_live = false
		}
	}
	if game_live && !game_view_should_render_rt(i32(_game_view_size.x), i32(_game_view_size.y)) {
		game_live = false
	}
	if !scene_live && !game_live do return

	gizmo_marks_rebuild()
	if scene_live {
		view := scene_render_view(_scene_view_size.x, _scene_view_size.y, unclipped_ortho = true)
		// The pointer in scene-image pixels, from the image's place last frame.
		mp := im.GetMousePos()
		io := im.GetIO()
		snapping := _gizmo_snap_active()
		imgui_busy := io.WantTextInput || im.IsPopupOpen(nil, im.PopupFlags_AnyPopupId | im.PopupFlags_AnyPopupLevel) || (overlay_wants_mouse() && !handles.dragging())
		if imgui_busy {
			gizmo_end_drag_if_any()
		}
		handles.frame_begin(view, handles.Input{
			mouse      = {mp.x - _scene_img_min.x, mp.y - _scene_img_min.y},
			hovered    = (scene_view_hovered || handles.dragging()) && !imgui_busy,
			down       = im.IsMouseDown(.Left) && !imgui_busy,
			clicked    = im.IsMouseClicked(.Left) && !imgui_busy,
			alt        = io.KeyAlt,
			shift      = io.KeyShift,
			snap       = snap_translate_step() if snapping else 0,
			snap_angle = _gizmo_snap_angle() if snapping else 0,
			is_local   = gizmo_space == .Local,
			is_center  = gizmo_pivot == .Center,
		})
		gizmos.set_view(view)
		gizmos.with_channel(.Tools)
		prev_suppress := engine.canvas_suppress_overlay_in_scene_3d()
		if !scene_2d_mode do engine.canvas_set_suppress_overlay_in_scene_3d(true)
		defer engine.canvas_set_suppress_overlay_in_scene_3d(prev_suppress)
		if len(sel_scene_items()) > 0 {
			quads := drawn_quads(view)
			for h in sel_scene_items() do draw_selection_outline(h, quads)
		}
		__scene_handles()
		vec3_owns_gizmo := vec3_gizmo_scene_frame()
		gizmo_tool_frame(vec3_owns_gizmo)
		if hooks.cad.draw_gizmos != nil {
			hooks.cad.draw_gizmos(gizmo_mode)
		}
		engine.eqs_set_debug_capture(nav_debug.show_eqs && scene_gizmos)
		if scene_gizmos {
			gizmos.with_channel(.Editor)
			__draw_gizmos()
			phase_editor_run(.DebugDraw)
			nav_debug_draw_overlay(view, is_scene_view = true)
			probe_debug_draw_overlay(view, is_scene_view = true)
		}
		handles.frame_end()
	}
	// The same procs again with the game camera, for the game view: each view
	// gets gizmos built for its own camera, pixel sizes included. With no
	// camera the game view shows none.
	if game_live {
		if v, ok := _game_gizmo_view(); ok {
			gizmos.with_view(v)
			gizmos.with_channel(.Editor_Game)
			__draw_gizmos()
			if nav_debug.show_in_game_view {
				nav_debug_draw_overlay(v, is_scene_view = false)
			}
			if probe_debug.show_in_game_view {
				probe_debug_draw_overlay(v, is_scene_view = false)
			}
		}
	}
}

// The game view's camera view at its last size: the highest-order camera, the
// one the game view renders last.
@(private)
_game_gizmo_view :: proc() -> (engine.Render_View, bool) {
	cam := engine.camera_active()
	if cam == nil || game_rt == nil || game_rt.width < 1 || game_rt.height < 1 do return {}, false
	return engine.camera_render_view(cam, f32(game_rt.width), f32(game_rt.height)), true
}
