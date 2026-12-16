package editor

import sdl "vendor:sdl3"
import "core:fmt"
import gfx "../engine/gfx"
import im "haati:external/odin-imgui"
import "menu"
import "../engine"
import "haati:engine/gizmos"
import "../engine/input"
import "haati:editor/icons"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "undo"
import "haati:editor/preview"
import editor_visuals "haati:editor/editor_visuals"

game_rt: ^gfx.Render_Target

// Unity's Game view size list: Free Aspect follows the window, an aspect
// letterboxes to that ratio, a fixed resolution renders at exactly those
// pixels. w/h are 0 for Free Aspect; for an aspect they are the ratio, for a
// resolution the pixel size (fixed = true).
Game_Size :: struct {
	label: cstring,
	w, h:  f32,
	fixed: bool,
}

GAME_SIZES :: []Game_Size{
	{"Free Aspect", 0, 0, false},
	{"16:9", 16, 9, false},
	{"16:10", 16, 10, false},
	{"4:3", 4, 3, false},
	{"21:9", 21, 9, false},
	{"1920x1080 Full HD", 1920, 1080, true},
	{"1280x720 HD", 1280, 720, true},
	{"2560x1440 QHD", 2560, 1440, true},
	{"3840x2160 4K UHD", 3840, 2160, true},
	{"1080x1920 Portrait FHD", 1080, 1920, true},
	{"750x1334 iPhone", 750, 1334, true},
}

// Selected entry in GAME_SIZES, the zoom applied to the resulting rect, and
// whether the size's width and height are swapped (portrait/landscape). All
// three persist in editor_settings.
game_size_index: int
game_scale: f32 = 1
game_size_flipped: bool
// The view menu's Gizmos toggle: gizmo hooks and gameplay gizmo shapes in the
// game view too (the scene view always shows them). Persists in editor_settings.
@(view_menu={view="Game", label="Gizmos"})
game_gizmos: bool

GAME_TOOLBAR_PAD :: f32(4)

// Unity's Game view backdrop outside the rendered rect.
GAME_BACKDROP :: im.Vec4{0.16, 0.16, 0.16, 1}

// Last frame's zoom floor, so the toolbar can tell "the user parked the zoom
// at the floor" (follow the view) from "the user picked this value".
@(private = "file")
_game_scale_floor: f32 = 1

// Height the game toolbar occupies, including its padding.
game_toolbar_height :: proc() -> f32 {
	return im.GetFrameHeight() + GAME_TOOLBAR_PAD * 2
}

// The rect the game renders into, inside a content area of `avail` pixels:
// the chosen size fitted and centered, then scaled. A fixed resolution that
// does not fit is scaled down to fit, the way Unity clamps its own preview.
game_target_rect :: proc(avail: im.Vec2) -> (size: im.Vec2) {
	sizes := GAME_SIZES
	idx := clamp(game_size_index, 0, len(sizes) - 1)
	e := sizes[idx]
	if game_size_flipped do e.w, e.h = e.h, e.w
	if e.w <= 0 || e.h <= 0 {
		size = avail // Free Aspect: the whole content area, zoom does not apply
		return
	}
	if e.fixed {
		// A resolution at zoom 1 is exactly its pixels.
		size = {e.w, e.h}
	} else {
		// An aspect has no pixel size of its own, so zoom 1 is the largest
		// rect of that ratio fitting the view.
		fit := min(avail.x / e.w, avail.y / e.h)
		size = {e.w * fit, e.h * fit}
	}
	size *= clamp(game_scale, game_min_scale(avail), GAME_SCALE_MAX)
	return
}

GAME_SCALE_MAX :: f32(5)

// Smallest zoom the slider allows: 1, or the zoom that fits the size in the
// view when its actual pixels are larger than the view.
game_min_scale :: proc(avail: im.Vec2) -> f32 {
	sizes := GAME_SIZES
	idx := clamp(game_size_index, 0, len(sizes) - 1)
	e := sizes[idx]
	if game_size_flipped do e.w, e.h = e.h, e.w
	if !e.fixed || e.w <= 0 || e.h <= 0 do return 1
	if avail.x <= 0 || avail.y <= 0 do return 1
	return min(1, min(avail.x / e.w, avail.y / e.h))
}

// Whether the game receives input during a simulation (docs/Simulate.md):
// Play focuses the view, a click on its image focuses it, a click anywhere
// else unfocuses it. main.odin blocks the game's input reads while unfocused.
game_view_focused: bool
game_window_focused: bool

// The image was under the mouse when it last drew. The focus decision uses
// it at the START of the next frame, before the simulation ticks, so the
// click that unfocuses the view never reaches the game.
_game_view_hovered:       bool
@(private = "file") _game_rect_min:           im.Vec2
@(private = "file") _game_rect_max:           im.Vec2
@(private = "file") _game_was_open:           bool
@(private = "file") _last_game_had_camera:    bool
@(private = "file") _last_game_drag_render_ns: u64

// Applied right before the Game window's Begin (draw_game_view): Play may
// have just opened the view, and focusing a window imgui has not created yet
// by name does nothing.
@(private = "file") _game_focus_pending: bool

game_view_focus :: proc() {
	game_view_focused = true
	_game_focus_pending = true
}

// Called once per frame before the simulation tick.
game_view_frame_begin :: proc() {
	clicked := im.IsMouseClicked(.Left) || im.IsMouseClicked(.Right) || im.IsMouseClicked(.Middle)
	if clicked {
		mp := im.GetMousePos()
		in_rect := _game_was_open &&
			mp.x >= _game_rect_min.x && mp.x <= _game_rect_max.x &&
			mp.y >= _game_rect_min.y && mp.y <= _game_rect_max.y
		game_view_focused = _game_view_hovered || in_rect
	}
}

init_game_view :: proc() {
	game_rt = gfx.rt_create(1, 1)
}

shutdown_game_view :: proc() {
	gfx.rt_destroy(game_rt)
	game_rt = nil
}

// The channels the game view draws: gizmos and icons recorded with its camera
// (.Editor_Game) with its Gizmos toggle, gameplay shapes (.Game) with the
// toggle or debug drawing on.
game_gizmo_channels :: proc() -> bit_set[engine.Gizmo_Channel] {
	channels: bit_set[engine.Gizmo_Channel]
	if game_gizmos do channels += {.Game, .Editor_Game}
	if engine.debug_draw_enabled do channels += {.Game}
	return channels
}

// Where a gizmo label lands on the game image: projected with the camera
// view `v` into the render target's pixels, scaled onto the image at
// `img_min` sized `img_size` (zoom and letterboxing), plus its own screen
// offset. ok=false behind the camera or off the image.
game_label_pos :: proc(v: engine.Render_View, img_min, img_size: [2]f32, l: engine.Gizmo_Label) -> ([2]f32, bool) {
	px, ok := gizmos.helper_project_in(v, l.pos)
	if !ok do return {}, false
	p := img_min + px * (img_size / [2]f32{max(v.width, 1), max(v.height, 1)})
	if p.x < img_min.x || p.y < img_min.y || p.x > img_min.x + img_size.x || p.y > img_min.y + img_size.y do return {}, false
	return p + l.offset_px, true
}

_game_vis_cache: struct {
	frame_idx:         u64,
	frame_will_render: bool,
	last_key:          u64,
	last_w, last_h:    i32,
	last_render_ns:    u64,
	settle_frames:     int,
	valid:             bool,
}

game_view_invalidate_rt :: proc() {
	_game_vis_cache.valid = false
	_game_vis_cache.settle_frames = max(_game_vis_cache.settle_frames, 3)
}

game_view_should_render_rt :: proc(w, h: i32) -> bool {
	if w < 1 || h < 1 do return false
	if _game_vis_cache.frame_idx == gfx.frame_index &&
	   _game_vis_cache.last_w == w &&
	   _game_vis_cache.last_h == h {
		return _game_vis_cache.frame_will_render
	}

	rt_w := w
	rt_h := h
	if rt_w > MAX_GAME_RT_DIM || rt_h > MAX_GAME_RT_DIM {
		s := min(f32(MAX_GAME_RT_DIM) / f32(rt_w), f32(MAX_GAME_RT_DIM) / f32(rt_h))
		rt_w = max(i32(f32(rt_w) * s), 1)
		rt_h = max(i32(f32(rt_h) * s), 1)
	}

	must_flush := mcp_bridge_has_pending_work() ||
	              (sim_is_active() && game_view_focused) ||
	              ((game_view_focused || game_window_focused || _game_view_hovered) && im.IsAnyItemActive()) ||
	              !_game_vis_cache.valid ||
	              game_rt == nil ||
	              game_rt.width != rt_w ||
	              game_rt.height != rt_h

	continuous_live := sim_is_active() ||
	                   engine.gpu_vfx_has_active_work() ||
	                   engine.reflection_probes_has_pending_work() ||
	                   engine.world_sdf_has_pending_work() ||
	                   preview.is_frame_active()

	kh := u64(14695981039346656037)
	mix :: #force_inline proc(a, b: u64) -> u64 { return (a ~ b) * 1099511628211 }
	world := engine.ctx_world()
	kh = mix(kh, u64(w))
	kh = mix(kh, u64(h))
	kh = mix(kh, u64(uintptr(world)))
	kh = mix(kh, u64(uintptr(engine.sm_scene_get_active())))
	kh = mix(kh, u64(engine.sm_loaded_scene_count()))
	if world != nil {
		kh = mix(kh, u64(world.transforms.count))
	}
	kh = mix(kh, engine.transform_mutation_generation())
	kh = mix(kh, engine.wg_dirty_generation())
	kh = mix(kh, undo.current_scene_mutation_seq())
	kh = mix(kh, u64(len(engine.mesh_cache)))
	kh = mix(kh, u64(len(engine.material_cache)))
	kh = mix(kh, game_gizmos ? 1 : 0)
	kh = mix(kh, engine.debug_draw_enabled ? 1 : 0)
	cam := engine.camera_active()
	kh = mix(kh, u64(uintptr(cam)))
	if cam != nil {
		kh = mix(kh, u64(transmute(u32)cam.fov))
		kh = mix(kh, u64(transmute(u32)cam.near_clip))
		kh = mix(kh, u64(transmute(u32)cam.far_clip))
		kh = mix(kh, u64(cam.render_layer_mask))
		kh = mix(kh, u64(cam.projection))
		kh = mix(kh, u64(transmute(u32)cam.orthographic_size))
		kh = mix(kh, u64(transmute(u32)cam.exposure))
	}
	_, hot_gen, _, _, _ := engine.hot_cartridge_status()
	kh = mix(kh, u64(hot_gen))
	kh = mix(kh, u64(engine.debug_print_hud_total_count()))

	now_ns := sdl.GetTicksNS()
	is_unfocused := !game_view_focused && !game_window_focused && !_game_view_hovered
	mode := editor_visuals.Viewport_Unfocused_Mode(editor_defaults.viewport_unfocused_mode)
	size_or_flush := must_flush || w != _game_vis_cache.last_w || h != _game_vis_cache.last_h || !_game_vis_cache.valid
	// During Play Mode (`sim_is_active()`), transforms mutate every tick (`kh != last_key`).
	// Respect BOTH `Strict_Idle` (stay frozen when unfocused unless resized/flushed) and `Smart_30Hz`
	// BEFORE letting routine key changes bypass throttling!
	throttled_unfocused := sim_is_active() && is_unfocused && (
		mode == .Strict_Idle ||
		(mode == .Smart_30Hz && _game_vis_cache.last_render_ns != 0 && (now_ns - _game_vis_cache.last_render_ns) < 33_333_333))
	should := false
	if size_or_flush || (kh != _game_vis_cache.last_key && !throttled_unfocused) {
		_game_vis_cache.last_key       = kh
		_game_vis_cache.last_w         = w
		_game_vis_cache.last_h         = h
		_game_vis_cache.valid          = true
		_game_vis_cache.last_render_ns = now_ns
		_game_vis_cache.settle_frames  = 2
		should = true
	} else if continuous_live {
		if !is_unfocused || mode == .Always_Live {
			_game_vis_cache.last_render_ns = now_ns
			should = true
		} else if mode == .Smart_30Hz {
			if _game_vis_cache.last_render_ns == 0 || now_ns - _game_vis_cache.last_render_ns >= 33_333_333 {
				_game_vis_cache.last_key       = kh
				_game_vis_cache.last_render_ns = now_ns
				should = true
			}
		}
	} else if _game_vis_cache.settle_frames > 0 {
		_game_vis_cache.settle_frames -= 1
		should = true
	}

	_game_vis_cache.frame_idx         = gfx.frame_index
	_game_vis_cache.frame_will_render = should
	return should
}

MAX_GAME_RT_DIM :: i32(4096)

render_game_rt :: proc(w, h: i32) -> bool {
	if w < 1 || h < 1 || game_rt == nil do return false
	rt_w := w
	rt_h := h
	if rt_w > MAX_GAME_RT_DIM || rt_h > MAX_GAME_RT_DIM {
		s := min(f32(MAX_GAME_RT_DIM) / f32(rt_w), f32(MAX_GAME_RT_DIM) / f32(rt_h))
		rt_w = max(i32(f32(rt_w) * s), 1)
		rt_h = max(i32(f32(rt_h) * s), 1)
	}
	gfx.rt_resize(game_rt, rt_w, rt_h)
	had_camera := engine.camera_active() != nil
	// Begins the pass (black clear when no camera) and leaves it open.
	engine.render_world_cameras(game_rt)
	// What the gizmo pass recorded this frame (gizmo_pass.odin): gizmos with
	// the view menu toggle, gameplay shapes with the toggle or debug drawing on.
	// Icons draw facing the game camera.
	channels := game_gizmo_channels()
	if v, ok := _game_gizmo_view(); ok && channels != {} {
		gizmos.with_view(v)
		gizmos.draw(channels)
	}
	gfx.pass_end()
	return had_camera
}

// Game view toolbar: Unity's size dropdown and scale slider. Drawn inside the
// window above the image, taking its own height.
@(private = "file")
_draw_game_toolbar :: proc(area: im.Vec2) {
	sizes := GAME_SIZES
	game_size_index = clamp(game_size_index, 0, len(sizes) - 1)

	im.PushStyleVarImVec2(.WindowPadding, im.Vec2{GAME_TOOLBAR_PAD, GAME_TOOLBAR_PAD})
	defer im.PopStyleVar()

	// Swap width and height of the selected size (Unity's portrait toggle).
	// Free Aspect follows the view, so there is nothing to swap.
	free := sizes[game_size_index].w <= 0 || sizes[game_size_index].h <= 0
	im.BeginDisabled(free)
	if widgets.toggle_button(icons.ICON_MD_SCREEN_ROTATION, game_size_flipped) {
		game_size_flipped = !game_size_flipped
	}
	widgets.tooltip(free ? "Flip width and height (needs a fixed aspect or resolution)" : "Flip width and height", im.HoveredFlags_AllowWhenDisabled)
	im.EndDisabled()

	im.SameLine()
	im.SetNextItemWidth(190)
	if im.BeginCombo("##game_size", sizes[game_size_index].label, {}) {
		for e, i in sizes {
			if im.Selectable(e.label, i == game_size_index) {
				game_size_index = i
			}
		}
		im.EndCombo()
	}
	im.SameLine()
	im.TextUnformatted("Scale")
	im.SameLine()
	// Zoom 1 is the size's actual pixels. The floor drops below 1 only when
	// those pixels do not fit the view, so the game is always fully visible.
	// Free Aspect fills the view, so zoom has nothing to scale.
	free_size := sizes[game_size_index].w <= 0 || sizes[game_size_index].h <= 0
	lo := game_min_scale(area)
	// Sitting at the floor means "match the view": the zoom follows the floor
	// as the view resizes, so the game stays exactly fitted instead of
	// sticking at the old fit and cropping or leaving a gap.
	if game_scale <= _game_scale_floor + 0.0001 {
		game_scale = lo
	}
	_game_scale_floor = lo
	game_scale = clamp(game_scale, lo, GAME_SCALE_MAX)
	// The slider takes the rest of the toolbar, so a wider view gives a longer
	// track (the inspector's range rows stretch the same way). The right pad
	// keeps the value box off the window edge.
	im.BeginDisabled(free_size)
	slider_w := max(im.GetContentRegionAvail().x - GAME_TOOLBAR_PAD, widgets.slider_width_for_track(40))
	widgets.slider_float("##game_scale", &game_scale, lo, GAME_SCALE_MAX, "%.2f", slider_w)
	widgets.tooltip(free_size ? "Zoom applies to a fixed aspect or resolution" : "Zoom the rendered rect. 1x is the size's actual pixels", im.HoveredFlags_AllowWhenDisabled)
	im.EndDisabled()
}

draw_game_view :: proc() {
	// Popped right after Begin — see draw_scene_view: the image wants zero
	// padding, the tooltips raised over it do not.
	im.PushStyleVarImVec2(.WindowPadding, im.Vec2{0, 0})
	if _game_focus_pending {
		_game_focus_pending = false
		im.SetNextWindowFocus()
	}
	open := wnd.begin(icons.TITLE_GAME, &menu.show_game, {.NoCollapse, .NoScrollbar, .NoScrollWithMouse})
	im.PopStyleVar()
	_game_was_open = open
	game_window_focused = open && im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	if open {
		wnd.decorate_floating_window(icons.TITLE_GAME, &menu.show_game)
		content_min := im.GetCursorScreenPos()
		full := im.GetContentRegionAvail()

		bar_h := game_toolbar_height()
		// Area under the toolbar, and the rect the game renders into inside it.
		area_min := im.Vec2{content_min.x, content_min.y + bar_h}
		area := im.Vec2{full.x, max(full.y - bar_h, 0)}

		if !sim_is_active() || !game_view_focused {
			g_hov := im.IsWindowHovered(im.HoveredFlags_RootWindow | im.HoveredFlags_ChildWindows)
			g_foc := im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
			if z_delta, z_reset := wnd.consume_ctrl_wheel(g_hov, g_foc, 0.12); z_reset || z_delta != 0 {
				sizes := GAME_SIZES
				idx := clamp(game_size_index, 0, len(sizes) - 1)
				free_sz := sizes[idx].w <= 0 || sizes[idx].h <= 0
				if !free_sz {
					lo_z := game_min_scale(area)
					game_scale = z_reset ? 1.0 : clamp(game_scale + z_delta, lo_z, GAME_SCALE_MAX)
					wnd.notify_zoom_hud("Game", game_scale)
				}
			}
		}
		// The area around the rendered rect (letterbox bars, zoomed-out
		// margins) is a fixed dark gray, Unity's Game view backdrop, so the
		// game's edges read against the same neutral in every theme.
		im.DrawList_AddRectFilled(im.GetWindowDrawList(), area_min, area_min + area, im.GetColorU32ImVec4(GAME_BACKDROP))

		im.SetCursorScreenPos(content_min + {GAME_TOOLBAR_PAD, GAME_TOOLBAR_PAD})
		im.BeginGroup()
		_draw_game_toolbar(area)
		im.EndGroup()

		avail := game_target_rect(area)
		w := i32(avail.x)
		h := i32(avail.y)

		if w > 0 && h > 0 {
			_game_visible_frame = gfx.frame_index
			_game_view_size     = {f32(w), f32(h)}
			win_vp := im.GetWindowViewport()
			drag_vp := viewport_active_dragged_os_viewport()
			dragging_this := drag_vp != nil && win_vp != nil && win_vp.ID_ == drag_vp.ID_
			skip_rt := viewport_should_skip_rt_render(win_vp, game_rt, w, h)
			if !skip_rt && !sim_is_active() && dragging_this && game_rt != nil && game_rt.width > 0 && game_rt.height > 0 {
				now_ns := sdl.GetTicksNS()
				if game_rt.width == w && game_rt.height == h {
					if _last_game_drag_render_ns != 0 && now_ns - _last_game_drag_render_ns < 50_000_000 {
						skip_rt = true
					}
				} else if abs(game_rt.width - w) <= 64 && abs(game_rt.height - h) <= 64 && _last_game_drag_render_ns != 0 && now_ns - _last_game_drag_render_ns < 80_000_000 {
					// Avoid rebuilding 8 swapchain/HDR/bloom textures every intermediate frame when dragging across mixed-DPI monitors
					skip_rt = true
				}
			}
			had_camera := _last_game_had_camera
			if !skip_rt && game_view_should_render_rt(w, h) {
				had_camera = render_game_rt(w, h)
				_last_game_had_camera = had_camera
				_last_game_drag_render_ns = sdl.GetTicksNS()
			}
			tex_id := im.TextureID(uintptr(gfx.rt_imgui_id(game_rt)))
			// Center the rect in the area; a scaled-up rect overflows equally
			// on both sides, matching Unity.
			offset := im.Vec2{max((area.x - avail.x) * 0.5, 0), max((area.y - avail.y) * 0.5, 0)}
			im.SetCursorScreenPos(area_min + offset)
			if tex_id != 0 {
				im.Image(im.TextureRef{_TexID = tex_id}, avail)
			} else {
				im.Dummy(avail)
			}

			// The image is the game's screen: mouse coordinates are relative
			// to it and its size is what the game unprojects with. In MAIN
			// window coordinates, like engine/input's mouse (it maps events
			// from popped-out OS windows into that space), and imgui works
			// in desktop coordinates — so this holds in any OS window.
			origin := im.GetMainViewport().Pos
			img_min := im.GetItemRectMin()
			img_max := im.GetItemRectMax()
			_game_rect_min = img_min
			_game_rect_max = img_max
			input.set_viewport({img_min.x - origin.x, img_min.y - origin.y}, {img_max.x - img_min.x, img_max.y - img_min.y})

			// Gizmo labels over the image, as the scene view draws them, for
			// the channels this view shows.
			if v, vok := _game_gizmo_view(); vok {
				dl := im.GetWindowDrawList()
				for l in gizmos.labels(game_gizmo_channels()) {
					if p, pok := game_label_pos(v, img_min, img_max - img_min, l); pok do _draw_handle_label(dl, p, l)
				}
				draw_debug_print_3d_overlay(dl, v, img_min, img_max)
			}

			img_hovered := im.IsItemHovered()

			// Draw registered in-game overlays (e.g. QuickMenu & Developer Console)
			engine.game_view_overlay_draw(
				{img_min.x, img_min.y},
				{img_max.x, img_max.y},
				img_hovered,
				game_view_focused,
			)
			draw_debug_print_hud_overlay(im.GetWindowDrawList(), img_min, img_max)

			// Keep game_view_focused alive when clicking interactive overlay widgets inside the Game View!
			_game_view_hovered = img_hovered || im.IsWindowHovered(im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem)

			if !had_camera {
				// Centered on the rendered rect, in screen coordinates (the
				// rect is offset by the toolbar and any letterboxing).
				msg: cstring = "No cameras rendering"
				text_size := im.CalcTextSize(msg)
				padding := im.Vec2{32, 16}
				text_pos := im.Vec2{
					img_min.x + (avail.x - text_size.x) * 0.5,
					img_min.y + (avail.y - text_size.y) * 0.5,
				}
				rect_min := text_pos - padding
				rect_max := text_pos + text_size + padding
				im.DrawList_AddRectFilled(im.GetWindowDrawList(), rect_min, rect_max, 0x99333333, 4)
				im.SetCursorScreenPos(text_pos)
				im.PushStyleColorImVec4(.Text, im.Vec4{1, 1, 1, 1})
				im.TextUnformatted(msg)
				im.PopStyleColor()
			}
		}
	} else {
		_game_view_hovered = false
	}
	im.End()
}

// Packs pure `[3]u8` RGB + time-fade alpha directly into Dear ImGui's native little-endian ABGR `u32` (zero float round-trip!).
@(private = "file")
_pack_rgb_u8_alpha :: #force_inline proc(rgb: [3]u8, alpha_norm: f32) -> u32 {
	a := u32(clamp(alpha_norm, f32(0.0), f32(1.0)) * 255.0 + 0.5)
	return u32(rgb[0]) | (u32(rgb[1]) << 8) | (u32(rgb[2]) << 16) | (a << 24)
}

// Draws queued `engine.print_screen` / Blueprint `Print String` lines in a non-overlapping,
// font-scaled, auto-wrapping corner stack anchored inside the viewport (never steals input focus).
draw_debug_print_hud_overlay :: proc(dl: ^im.DrawList, img_min, img_max: im.Vec2) {
	if dl == nil || img_max.x - img_min.x < 60 || img_max.y - img_min.y < 60 do return
	entries: [engine.DEBUG_PRINT_MAX_ENTRIES]engine.Debug_Print_Entry
	count := engine.debug_print_hud_snapshot(entries[:])
	if count <= 0 do return

	im.DrawList_PushClipRect(dl, img_min, img_max, true)
	defer im.DrawList_PopClipRect(dl)

	font       := im.GetFont()
	base_sz    := max(im.GetFontSize(), f32(10.0))
	vp_w       := img_max.x - img_min.x
	max_card_w := clamp(vp_w * 0.45, f32(200.0), f32(520.0))
	pad_x      :: f32(9.0)
	pad_y      :: f32(5.0)
	accent_w   :: f32(3.0)
	max_text_w := max(max_card_w - pad_x * 2 - accent_w, f32(80.0))

	x            := img_min.x + 12.0
	y            := img_min.y + 12.0
	bottom_limit := img_max.y - 26.0

	for i := 0; i < count; i += 1 {
		e := &entries[i]
		if e.text_len <= 0 do continue
		msg_c := cstring(raw_data(e.text_buf[:]))
		fscale := e.font_scale > 0 ? clamp(e.font_scale, f32(0.5), f32(4.0)) : f32(1.0)
		font_sz := base_sz * fscale

		sz := im.Font_CalcTextSizeA(font, font_sz, max_text_w, max_text_w, msg_c)
		text_w := clamp(sz.x, f32(24.0), max_text_w)
		text_h := max(sz.y, font_sz)
		card_w := text_w + pad_x * 2 + accent_w
		card_h := text_h + pad_y * 2 + 2.0

		if y + card_h > bottom_limit {
			rem := 0
			for j := i; j < count; j += 1 {
				if entries[j].text_len > 0 do rem += 1
			}
			if rem > 0 && y + base_sz + 8.0 <= img_max.y - 4.0 {
				more_c := fmt.ctprintf("+%d more", rem)
				msz := im.CalcTextSize(more_c)
				p_min := im.Vec2{x, y}
				p_max := im.Vec2{x + msz.x + 14.0, y + msz.y + 6.0}
				im.DrawList_AddRectFilled(dl, p_min, p_max, im.GetColorU32ImVec4({0.07, 0.09, 0.14, 0.86}), 4.0)
				im.DrawList_AddText(dl, {p_min.x + 7.0, p_min.y + 3.0}, im.GetColorU32ImVec4({0.75, 0.85, 0.96, 0.92}), more_c)
			}
			break
		}

		fade       := clamp(e.remaining / 0.35, f32(0.0), f32(1.0))
		bg_col     := _pack_rgb_u8_alpha({13, 18, 28}, 0.78 * fade)
		border_col := _pack_rgb_u8_alpha(e.color, 0.35 * fade)
		stripe_col := _pack_rgb_u8_alpha(e.color, 0.92 * fade)
		fg_col     := _pack_rgb_u8_alpha(e.color, fade)

		r_min := im.Vec2{x, y}
		r_max := im.Vec2{x + card_w, y + card_h}
		im.DrawList_AddRectFilled(dl, r_min, r_max, bg_col, 4.0)
		im.DrawList_AddRect(dl, r_min, r_max, border_col, 4.0, 1.0)
		im.DrawList_AddRectFilled(dl, r_min, {r_min.x + accent_w, r_max.y}, stripe_col, 2.0)

		life_t := e.total > 0.001 ? clamp(e.remaining / e.total, f32(0.0), f32(1.0)) : f32(1.0)
		bar_min := im.Vec2{r_min.x + accent_w, r_max.y - 2.0}
		bar_max := im.Vec2{r_min.x + accent_w + max((card_w - accent_w) * life_t, f32(2.0)), r_max.y}
		im.DrawList_AddRectFilled(dl, bar_min, bar_max, stripe_col, 0.0)

		im.DrawList_AddTextImFontPtr(dl, font, font_sz, {r_min.x + accent_w + pad_x, r_min.y + pad_y}, fg_col, msg_c, nil, max_text_w)
		y += card_h + 6.0
	}
}

// Draws queued `engine.print_world_3d` / Blueprint `Print String 3D` billboard labels projected
// through `v` onto the viewport (`img_min..img_max`), stacking colliding labels vertically.
draw_debug_print_3d_overlay :: proc(dl: ^im.DrawList, v: engine.Render_View, img_min, img_max: im.Vec2) {
	if dl == nil || img_max.x - img_min.x < 40 || img_max.y - img_min.y < 40 || v.width < 1 || v.height < 1 do return
	entries: [engine.DEBUG_PRINT_3D_MAX_ENTRIES]engine.Debug_Print_3D_Entry
	count := engine.debug_print_3d_snapshot(entries[:])
	if count <= 0 do return

	im.DrawList_PushClipRect(dl, img_min, img_max, true)
	defer im.DrawList_PopClipRect(dl)

	font    := im.GetFont()
	base_sz := max(im.GetFontSize(), f32(10.0))
	scale_to_img := (img_max - img_min) / im.Vec2{max(v.width, 1), max(v.height, 1)}

	placed: [engine.DEBUG_PRINT_3D_MAX_ENTRIES][4]f32
	placed_cnt := 0

	for i := 0; i < count; i += 1 {
		e := &entries[i]
		if e.text_len <= 0 do continue
		px, ok := gizmos.helper_project_in(v, e.world_pos)
		if !ok do continue
		p := img_min + px * scale_to_img
		if p.x < img_min.x - 40 || p.y < img_min.y - 40 || p.x > img_max.x + 40 || p.y > img_max.y + 40 do continue

		msg_c  := cstring(raw_data(e.text_buf[:]))
		fscale := e.font_scale > 0 ? clamp(e.font_scale, f32(0.5), f32(4.0)) : f32(1.0)
		font_sz := base_sz * fscale
		max_w  := f32(340.0)
		sz     := im.Font_CalcTextSizeA(font, font_sz, max_w, max_w, msg_c)
		pad    := im.Vec2{8.0, 4.0}
		box_w  := clamp(sz.x, f32(20.0), max_w) + pad.x * 2
		box_h  := max(sz.y, font_sz) + pad.y * 2

		max_bx := max(img_min.x + 6.0, img_max.x - box_w - 6.0)
		max_by := max(img_min.y + 6.0, img_max.y - box_h - 6.0)
		bx := clamp(p.x - box_w * 0.5, img_min.x + 6.0, max_bx)
		by := clamp(p.y - box_h - 16.0, img_min.y + 6.0, max_by)

		// De-overlap billboard pills vertically so stacked world prints remain readable.
		for pass := 0; pass < 4; pass += 1 {
			moved := false
			for k := 0; k < placed_cnt; k += 1 {
				pr := placed[k]
				if bx < pr[2] && bx + box_w > pr[0] && by < pr[3] && by + box_h > pr[1] {
					by = max(img_min.y + 4.0, pr[1] - box_h - 4.0)
					moved = true
				}
			}
			if !moved do break
		}
		if placed_cnt < len(placed) {
			placed[placed_cnt] = {bx, by, bx + box_w, by + box_h}
			placed_cnt += 1
		}

		fade       := clamp(e.remaining / 0.35, f32(0.0), f32(1.0))
		bg_col     := _pack_rgb_u8_alpha({13, 18, 28}, 0.84 * fade)
		border_col := _pack_rgb_u8_alpha(e.color, 0.82 * fade)
		fg_col     := _pack_rgb_u8_alpha(e.color, fade)

		box_min := im.Vec2{bx, by}
		box_max := im.Vec2{bx + box_w, by + box_h}
		im.DrawList_AddCircleFilled(dl, p, 3.0, border_col, 8)
		im.DrawList_AddLine(dl, p, {bx + box_w * 0.5, box_max.y}, border_col, 1.2)
		im.DrawList_AddRectFilled(dl, box_min, box_max, bg_col, 5.0)
		im.DrawList_AddRect(dl, box_min, box_max, border_col, 5.0, 1.2)
		im.DrawList_AddTextImFontPtr(dl, font, font_sz, box_min + pad, fg_col, msg_c, nil, max_w)
	}
}
