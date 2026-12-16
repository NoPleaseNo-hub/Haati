package haati_ui

// RectMask2D: clips all descendant UI graphics to this node's resolved rect
// (inset by `padding`) using the GPU hardware scissor pass on `Draw_Quad` AND
// clips pointer raycasts in `canvas_raycast` so clipped buttons cannot be clicked.

import "haati:engine"

@(component={menu="UI/RectMask2D"})
@(typ_guid={guid = "8d3e4f12-9a51-4c7b-8e20-61b4f3a2c901"})
RectMask2D :: struct {
	using base: engine.CompData,
	// Inset margins in canvas units: [left, bottom, right, top].
	padding: [4]f32 `decor:tooltip(desc="Clip inset margins in canvas units: Left, Bottom, Right, Top.")`,
}

reset_RectMask2D :: proc(m: ^RectMask2D) {
	m.padding = {}
}

rect_mask_modifier_provider :: proc(tH: engine.Transform_Handle, rect: engine.Rect, xform: matrix[4, 4]f32) -> (mod: engine.Canvas_Node_Modifier, ok: bool) {
	_, mask := engine.transform_get_comp(tH, RectMask2D)
	if mask == nil || !mask.enabled do return {}, false

	padded := engine.Rect{
		pos  = {rect.pos.x + mask.padding[0], rect.pos.y + mask.padding[1]},
		size = {
			max(rect.size.x - mask.padding[0] - mask.padding[2], 0),
			max(rect.size.y - mask.padding[1] - mask.padding[3], 0),
		},
	}
	corners := engine.rect_corners(padded, xform)
	lo := corners[0].xy
	hi := corners[0].xy
	for k in 1 ..< 4 {
		lo.x = min(lo.x, corners[k].x)
		lo.y = min(lo.y, corners[k].y)
		hi.x = max(hi.x, corners[k].x)
		hi.y = max(hi.y, corners[k].y)
	}
	return engine.Canvas_Node_Modifier{
		has_clip  = true,
		clip_rect = engine.Rect{pos = lo, size = hi - lo},
	}, true
}
