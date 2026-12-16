package haati_ui

// CanvasGroup: cascades opacity (`alpha`), `interactable`, and `blocks_raycasts`
// down an entire UI subtree (e.g. fading/disabling modal dialogs or HUD groups).

import "haati:engine"

@(component={menu="UI/CanvasGroup"})
@(typ_guid={guid = "4f9c2b81-3e64-4a15-9d72-18e5c0b7a402"})
CanvasGroup :: struct {
	using base:           engine.CompData,
	alpha:                f32  `decor:range(0, 1) decor:tooltip(desc="Opacity multiplier applied to all graphics under this node.")`,
	interactable:         bool `decor:tooltip(desc="When false, disables Button/Slider/Toggle interaction in this subtree.")`,
	blocks_raycasts:      bool `decor:tooltip(desc="When false, pointer raycasts pass straight through this subtree.")`,
	ignore_parent_groups: bool `decor:tooltip(desc="When true, ignores ancestor CanvasGroup alpha/interactable/blocks_raycasts settings.")`,
}

reset_CanvasGroup :: proc(cg: ^CanvasGroup) {
	cg.alpha = 1.0
	cg.interactable = true
	cg.blocks_raycasts = true
	cg.ignore_parent_groups = false
}

canvas_group_modifier_provider :: proc(tH: engine.Transform_Handle, rect: engine.Rect, xform: matrix[4, 4]f32) -> (mod: engine.Canvas_Node_Modifier, ok: bool) {
	_, _ = rect, xform
	_, cg := engine.transform_get_comp(tH, CanvasGroup)
	if cg == nil || !cg.enabled do return {}, false
	return engine.Canvas_Node_Modifier{
		has_group            = true,
		alpha                = clamp(cg.alpha, 0.0, 1.0),
		interactable         = cg.interactable,
		blocks_raycasts      = cg.blocks_raycasts,
		ignore_parent_groups = cg.ignore_parent_groups,
	}, true
}

// Walks `tH` and its ancestors to evaluate whether CanvasGroup allows interaction.
canvas_group_is_interactable :: proc(tH: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil || tH == {} do return true
	h := tH
	for h != {} {
		if _, cg := engine.transform_get_comp(h, CanvasGroup); cg != nil && cg.enabled {
			if !cg.interactable do return false
			if cg.ignore_parent_groups do return true
		}
		t := engine.pool_get(&w.transforms, engine.Handle(h))
		if t == nil do break
		h = engine.Transform_Handle(t.parent.handle)
	}
	return true
}
