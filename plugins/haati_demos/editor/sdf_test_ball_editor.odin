package haati_demos_editor

// Editor creator menu item & Scene3D pick provider for `SDFTestBall` (Slime Lens).
// Lives inside optional `plugins/haati_demos/editor` so core `haati/editor` carries
// zero references to demo toys.

import "core:math"
import "core:math/linalg"
import engine "haati:engine"
import "haati:engine/gizmos"
import "haati:editor/handles"
import "haati:editor/undo"
import demos "haati:packages/haati_demos"

@(menu_item={path="GameObject/3D Object/SDF Testing Ball (Slime Lens)", order=45})
create_sdf_test_ball_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	parent := engine.inspector_active_selection()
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
	engine.inspector_request_selection_op(tH, .Set)
	engine.inspector_request_select(tH)
}

@(phase={key=engine.Phase.EditorInit, order=3, mode=Editor})
sdf_test_ball_pick_install :: proc() {
	@(static) registered := false
	if !registered {
		registered = true
		handles.pick_register(handles.Pick_Provider{
			click  = _sdf_test_ball_pick_click,
			band   = _sdf_test_ball_pick_band,
			bounds = _sdf_test_ball_selection_bounds,
		})
	}
}

@(private = "file")
_sdf_test_ball_world_sphere :: proc(comp: ^demos.SDFTestBall) -> (center: [3]f32, radius: f32) {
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
	sb_pool := demos.s_d_f_test_balls(w)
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
	sb_pool := demos.s_d_f_test_balls(w)
	if sb_pool == nil do return

	it := engine.pool_iterator(sb_pool)
	for comp, _ in engine.pool_next(&it) {
		if !comp.enabled do continue
		owner_h := engine.Transform_Handle(comp.owner)
		if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do continue
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if engine.node_is_locked_in_hierarchy(owner_h) do continue

		center, radius := _sdf_test_ball_world_sphere(comp)
		lo := center - [3]f32{radius, radius, radius}
		hi := center + [3]f32{radius, radius, radius}
		corners := [8][3]f32{
			{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {lo.x, hi.y, lo.z}, {hi.x, hi.y, lo.z},
			{lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {lo.x, hi.y, hi.z}, {hi.x, hi.y, hi.z},
		}
		pmin := [2]f32{max(f32), max(f32)}
		pmax := [2]f32{-max(f32), -max(f32)}
		any_ok := false
		for c in corners {
			if px, pok := gizmos.helper_project_in(view, c); pok {
				pmin.x = min(pmin.x, px.x)
				pmin.y = min(pmin.y, px.y)
				pmax.x = max(pmax.x, px.x)
				pmax.y = max(pmax.y, px.y)
				any_ok = true
			}
		}
		if any_ok && pmax.x >= rmin.x && pmin.x <= rmax.x && pmax.y >= rmin.y && pmin.y <= rmax.y {
			append(out, owner_h)
		}
	}
}

@(private = "file")
_sdf_test_ball_selection_bounds :: proc(tH: engine.Transform_Handle) -> (center: [3]f32, radius: f32, ok: bool) {
	w := engine.ctx_world()
	if w == nil || tH == {} do return {}, 0, false
	_, comp := demos.get_comp(tH, demos.SDFTestBall)
	if comp == nil || !comp.enabled do return {}, 0, false
	c, r := _sdf_test_ball_world_sphere(comp)
	return c, max(r, f32(0.25)), true
}
