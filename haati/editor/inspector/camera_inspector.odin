package inspector

// Core `engine.Camera` inspector wrapper (Culling Layers combo).
// Owned by core `haati/editor/inspector` so `engine.Camera` does not depend on `plugins/mhgui`.

import "core:strings"
import im "haati:external/odin-imgui"
import engine "../../engine"

@(phase={key=engine.Phase.EditorInit, order=1, mode=Editor})
_camera_inspector_install :: proc() {
	add_component_wrapper(typeid_of(engine.Camera), _camera_inspector)
}

@(private = "file")
_camera_inspector :: proc(ctx: ^Component_Ctx) {
	draw(ctx)
	cam := cast(^engine.Camera)ctx.ptr
	if cam == nil do return

	im.Spacing()
	preview := engine.render_layer_name(cam.render_layer_mask)
	if cam.render_layer_mask == (engine.RENDER_LAYER_ALL & ~engine.RENDER_LAYER_UI) {
		preview = "Everything Except UI"
	}
	im.SetNextItemWidth(-1)
	if im.BeginCombo("Culling Layers", strings.clone_to_cstring(preview, context.temp_allocator)) {
		if im.MenuItem("Everything (All Layers)", nil, cam.render_layer_mask == engine.RENDER_LAYER_ALL) {
			cam.render_layer_mask = engine.RENDER_LAYER_ALL
			mark_inspector_changed()
		}
		if im.MenuItem("Everything Except UI (World Camera)", nil, cam.render_layer_mask == (engine.RENDER_LAYER_ALL & ~engine.RENDER_LAYER_UI)) {
			cam.render_layer_mask = engine.RENDER_LAYER_ALL & ~engine.RENDER_LAYER_UI
			mark_inspector_changed()
		}
		if im.MenuItem("UI Layer Only (UI Camera)", nil, cam.render_layer_mask == engine.RENDER_LAYER_UI) {
			cam.render_layer_mask = engine.RENDER_LAYER_UI
			mark_inspector_changed()
		}
		im.Separator()
		for def in engine.RENDER_LAYER_DEFS {
			has_bit := (cam.render_layer_mask & def.mask) != 0
			if im.Checkbox(strings.clone_to_cstring(def.name, context.temp_allocator), &has_bit) {
				if has_bit {
					cam.render_layer_mask |= def.mask
				} else {
					cam.render_layer_mask &= ~def.mask
				}
				mark_inspector_changed()
			}
		}
		im.EndCombo()
	}
}
