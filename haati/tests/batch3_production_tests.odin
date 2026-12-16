package tests

// =============================================================================
// Batch 3 Production Regression Suite:
//   - 3A: Swept TOI CCD (200 m/s sphere vs 0.1m thin wall in SI & XPBD),
//         Joint Motors & Springs (Hinge motor, Slider spring),
//         PhysicsJoint3D preservation across dirty collider rebuilds.
//   - 3B: Mesh LOD distance selection (including unsorted LOD arrays),
//         Post-FX FXAA / Procedural Skybox / Fog config gating,
//         Generic RTTI per-scene VRAM / mesh cache eviction.
//   - 3C: mhgui Image.Filled (Horizontal/Vertical/Radial_360), Slider, Toggle,
//         RectMask2D GPU scissor + raycast clipping, CanvasGroup alpha/raycast/
//         interactable cascade, and 2D spatial per-canvas UI navigation.
// =============================================================================

import "base:runtime"
import "core:math/linalg"
import "core:testing"

import engine "haati:engine"
import gfx "haati:engine/gfx"
import haati_ui "haati:packages/haati_ui"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

@(test)
test_batch3a_swept_toi_ccd_no_tunneling_si_and_xpbd :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := runtime.default_allocator()

	for use_si in ([2]bool{true, false}) {
		cfg := sdf.sdf_fast_config()
		cfg.gravity = {0, 0, 0}
		cfg.use_multithreading = false
		cfg.track_contact_events = true
		cfg.use_linearized_solver = use_si

		sw := sdf.sdf_world_create(cfg, alloc)
		defer sdf.sdf_world_destroy(sw, alloc)

		// Thin 0.1m wall centered at z = 0 (thickness along Z = 0.1m).
		wall := sdf.sdf_add_box(sw, {0, 0, 0}, {5.0, 5.0, 0.05}, body_type = .Static)
		testing.expect(t, wall != sdf.SDF_INVALID_BODY, "thin wall must spawn")

		// High-speed 200 m/s bullet (travels 3.33m per 60Hz frame >> 0.1m wall).
		bullet := sdf.sdf_add_sphere(sw, {0, 0, -2.0}, 0.15, .Dynamic)
		testing.expect(t, bullet != sdf.SDF_INVALID_BODY, "CCD bullet must spawn")
		sw.bodies[bullet].vel = {0, 0, 200.0}
		sw.bodies[bullet].restitution = 0.25
		sw.bodies[bullet].continuous_cd = true

		hit_wall := false
		for _ in 0 ..< 5 {
			sdf.sdf_world_step(sw, 1.0 / 60.0)
			for ev in sw.contact_begin {
				if (ev.body_a == bullet && ev.body_b == wall) || (ev.body_a == wall && ev.body_b == bullet) {
					hit_wall = true
				}
			}
			testing.expect(t, sw.bodies[bullet].pos.z < 0.0, "200 m/s CCD sphere must NEVER tunnel past z=0 thin wall")
		}
		testing.expect(t, hit_wall, "swept TOI CCD must emit a contact event with the thin wall")
		testing.expect(t, sw.bodies[bullet].vel.z <= 0.1, "bullet forward velocity must be arrested/reflected by wall")
	}
}

@(test)
test_batch3a_joint_motors_springs_and_dirty_collider_preservation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := runtime.default_allocator()

	// 1. Hinge Motor + Slider Spring directly in physics_sdf
	{
		cfg := sdf.sdf_fast_config()
		cfg.gravity = {0, 0, 0}
		cfg.use_multithreading = false
		cfg.use_linearized_solver = true
		sw := sdf.sdf_world_create(cfg, alloc)
		defer sdf.sdf_world_destroy(sw, alloc)

		anchor := sdf.sdf_add_box(sw, {0, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Static)
		rotor  := sdf.sdf_add_box(sw, {0, 1.5, 0}, {0.4, 0.4, 0.4}, body_type = .Dynamic)
		hinge  := sdf.sdf_add_hinge_joint(sw, anchor, rotor, {0, 1.5, 0}, {0, 0, 0}, axis_a = {0, 1, 0}, axis_b = {0, 1, 0})
		testing.expect(t, hinge != sdf.SDF_INVALID_BODY, "motorized hinge joint must create")
		sw.joints[hinge].use_motor = true
		sw.joints[hinge].motor_target_vel = 4.0
		sw.joints[hinge].motor_max_force = 60.0

		slider_body := sdf.sdf_add_sphere(sw, {0, 3, 0}, 0.25, .Dynamic)
		slider_j    := sdf.sdf_add_slider_joint(sw, anchor, slider_body, {0, 3, 0}, {0, 0, 0}, axis_a = {1, 0, 0}, axis_b = {1, 0, 0})
		testing.expect(t, slider_j != sdf.SDF_INVALID_BODY, "spring slider joint must create")
		sw.joints[slider_j].use_spring = true
		sw.joints[slider_j].spring_target = 1.5
		sw.joints[slider_j].spring_stiffness = 40.0
		sw.joints[slider_j].spring_damping = 6.0

		for _ in 0 ..< 40 {
			sdf.sdf_world_step(sw, 1.0 / 60.0)
			free_all(context.temp_allocator)
		}
		testing.expect(t, abs(sw.bodies[rotor].ang_vel.y) > 1.5, "hinge motor must drive angular velocity around Y")
		testing.expect(t, sw.bodies[slider_body].pos.x > 0.7 && sw.bodies[slider_body].pos.x < 2.2, "slider spring must pull body toward 1.5m target")
		testing.expect(t, abs(sw.bodies[slider_body].pos.y - 3.0) < 0.15, "slider must constrain perpendicular Y axis")
	}

	// 2. PhysicsJoint3D survives dirty collider rebuild without falsely flagging is_broken
	{
		tc := test_ctx_begin()
		context.user_ptr = &tc.uc
		defer test_ctx_end(tc)
		defer physics3d.physics_shutdown()

		root := engine.Transform_Handle(tc.scene.root.handle)
		a_h := engine.transform_new("JointBodyA", root)
		b_h := engine.transform_new("JointBodyB", root)
		engine.transform_set_local_position(a_h, {0, 2, 0})
		engine.transform_set_local_position(b_h, {0, 1, 0})

		_, rb_a := engine.transform_get_or_add_comp(a_h, physics3d.Rigidbody)
		rb_a.is_kinematic = true
		_, col_a := engine.transform_get_or_add_comp(a_h, physics3d.BoxCollider)
		col_a.size = {1, 1, 1}

		_, rb_b := engine.transform_get_or_add_comp(b_h, physics3d.Rigidbody)
		rb_b.is_kinematic = false
		_, col_b := engine.transform_get_or_add_comp(b_h, physics3d.BoxCollider)
		col_b.size = {0.5, 0.5, 0.5}

		_, joint := engine.transform_get_or_add_comp(b_h, physics3d.PhysicsJoint3D)
		joint.kind = .Hinge
		joint.connected_body = engine.Ref{handle = engine.Handle(a_h)}
		joint.use_motor = true
		joint.motor_target_vel = 3.0
		joint.motor_max_force = 30.0

		physics3d.physics_step(1.0 / 60.0)
		testing.expect(t, joint.constraint != nil, "PhysicsJoint3D must attach on first physics step")
		testing.expect(t, !joint.is_broken, "fresh joint must not be broken")
		old_joint_id := joint.constraint.id

		// Changing BoxCollider.size automatically triggers a dirty collider rebuild on Body B!
		col_b.size = {0.6, 0.6, 0.6}
		physics3d.physics_step(1.0 / 60.0)
		testing.expect(t, !joint.is_broken, "dirty collider rebuild must NOT falsely mark PhysicsJoint3D as broken")
		testing.expect(t, joint.constraint != nil, "surviving PhysicsJoint3D must cleanly re-attach after collider rebuild")
		testing.expect(t, joint.constraint.id != old_joint_id, "dirty collider rebuild must recreate & re-attach SDF joint")
	}
}

@(test)
test_batch3b_mesh_lods_post_fx_and_scene_eviction :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Mesh LOD distance selection (unsorted LOD table)
	g0 := engine.Asset_GUID{1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}
	g1 := engine.Asset_GUID{1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2}
	g2 := engine.Asset_GUID{1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3}
	lods := [2]engine.Mesh_LOD{
		{mesh = g2, max_distance = 35.0},
		{mesh = g1, max_distance = 12.0},
	}
	m_near, p_near := engine.mesh_renderer_select_lod(g0, 2, lods[:], {0, 0, 0}, {0, 0, 5})
	testing.expect_value(t, m_near, g0)
	testing.expect_value(t, p_near, i32(2))

	m_mid, p_mid := engine.mesh_renderer_select_lod(g0, 2, lods[:], {0, 0, 0}, {0, 0, 20})
	testing.expect_value(t, m_mid, g1)
	testing.expect_value(t, p_mid, i32(0))

	m_far, p_far := engine.mesh_renderer_select_lod(g0, 2, lods[:], {0, 0, 0}, {0, 0, 50})
	testing.expect_value(t, m_far, g2)
	testing.expect_value(t, p_far, i32(0))

	// 2. Post-FX FXAA / Skybox / Fog gating
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	saved_gs := engine.graphics_settings
	defer { engine.graphics_settings = saved_gs }

	engine.graphics_settings.fxaa_enabled = true
	engine.graphics_settings.skybox_enabled = true
	engine.graphics_settings.fog_enabled = true
	engine.graphics_settings.fog_density = 0.02

	cam_ortho: engine.Camera
	engine.reset_Camera(&cam_ortho)
	cam_ortho.projection = .Orthographic
	pfx_2d := engine.camera_post_fx_config(&cam_ortho)
	testing.expect(t, !pfx_2d.fxaa_enabled, "2D/orthographic camera must disable FXAA")
	testing.expect(t, !pfx_2d.skybox_enabled, "2D/orthographic camera must disable 3D skybox")
	testing.expect(t, !pfx_2d.fog_enabled, "2D/orthographic camera must disable 3D fog")

	// With a directional light in the scene, 3D perspective camera enables skybox + FXAA + fog.
	root := engine.Transform_Handle(tc.scene.root.handle)
	sun_h := engine.transform_new("Batch3B_Sun", root)
	_, sun_l := engine.transform_get_or_add_comp(sun_h, engine.Light)
	sun_l.type = .Directional
	sun_l.intensity = 1.5

	cam_3d: engine.Camera
	engine.reset_Camera(&cam_3d)
	pfx_3d := engine.camera_post_fx_config(&cam_3d)
	testing.expect(t, pfx_3d.fxaa_enabled, "3D perspective camera must honor fxaa_enabled")
	testing.expect(t, pfx_3d.skybox_enabled, "lit 3D scene must enable procedural skybox")
	testing.expect(t, pfx_3d.fog_enabled, "3D camera must honor fog_enabled")

	// 3. Per-scene generic RTTI mesh cache eviction
	keep_guid  := engine.Asset_GUID{9, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}
	stale_guid := engine.Asset_GUID{9, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2}
	tri_v := [3]gfx.Vertex{
		{position = {0, 0, 0}, normal = {0, 1, 0}},
		{position = {1, 0, 0}, normal = {0, 1, 0}},
		{position = {0, 0, 1}, normal = {0, 1, 0}},
	}
	tri_i := [3]u32{0, 1, 2}
	_, ok_k := engine.mesh_upsert_procedural(keep_guid, tri_v[:], tri_i[:], mark_sdf_dirty = false)
	_, ok_s := engine.mesh_upsert_procedural(stale_guid, tri_v[:], tri_i[:], mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(keep_guid, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(stale_guid, mark_sdf_dirty = false)
	testing.expect(t, ok_k && ok_s, "procedural test meshes must insert")

	ent_h := engine.transform_new("MeshHolder", root)
	_, mf := engine.transform_get_or_add_comp(ent_h, engine.MeshFilter)
	mf.mesh.guid = keep_guid

	_, evicted_meshes := engine.scene_evict_unused_assets()
	testing.expect(t, evicted_meshes >= 1, "unused procedural mesh must be evicted")
	testing.expect(t, engine.mesh_is_cached(keep_guid), "live scene mesh must stay resident")
	testing.expect(t, !engine.mesh_is_cached(stale_guid), "unreferenced mesh must be evicted")
}

@(test)
test_batch3c_mhgui_widgets_mask_group_and_2d_nav :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	haati_ui.haati_ui_package_init()

	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	root := engine.Transform_Handle(tc.scene.root.handle)

	// 1. Image_Type.Filled (Horizontal, Vertical, Radial_360)
	{
		img: haati_ui.Image
		haati_ui.reset_Image(&img)
		img.image_type = .Filled
		img.fill_method = .Horizontal
		img.fill_amount = 0.5
		quads := make([dynamic]engine.Graphic_Quad, context.temp_allocator)
		haati_ui.populate_image(&img, engine.Rect{pos = {0, 0}, size = {200, 40}}, &quads)
		testing.expect_value(t, len(quads), 1)
		testing.expect(t, abs(quads[0].size.x - 100.0) < 1e-3, "50% horizontal fill must emit half-width quad")

		clear(&quads)
		img.fill_method = .Radial_360
		img.fill_amount = 0.5
		haati_ui.populate_image(&img, engine.Rect{pos = {0, 0}, size = {100, 100}}, &quads)
		testing.expect_value(t, len(quads), 4) // 4 x 1/8-turn convex wedges = 180 deg
		testing.expect(t, quads[0].has_custom_corners, "radial fill must use custom_corners wedges")
	}

	// 2. Canvas + RectMask2D + CanvasGroup + Slider + Toggle + 2D Spatial Navigation
	canvas_a := engine.transform_new("CanvasA", root)
	_, cv_a := engine.transform_get_or_add_comp(canvas_a, engine.Canvas)
	cv_a.render_mode = .ScreenSpaceOverlay
	cv_a.sort_order = 10
	_, _ = engine.transform_get_or_add_comp(canvas_a, engine.GraphicRaycaster)

	// RectMask2D clipping box at [100..300, 100..300] (canvas y-up)
	mask_h := engine.transform_new("MaskPanel", canvas_a)
	_, mask_rt := engine.transform_get_or_add_comp(mask_h, engine.RectTransform)
	mask_rt.anchor_min = {0, 0}
	mask_rt.anchor_max = {0, 0}
	mask_rt.pivot = {0, 0}
	mask_rt.anchored_position = {100, 100, 0}
	mask_rt.size_delta = {200, 200}
	_, _ = engine.transform_get_or_add_comp(mask_h, haati_ui.RectMask2D)
	_, cg := engine.transform_get_or_add_comp(mask_h, haati_ui.CanvasGroup)
	cg.alpha = 0.5
	cg.interactable = true
	cg.blocks_raycasts = true

	// Child image extends OUTSIDE mask: [50..350, 150..250]
	child_img_h := engine.transform_new("ClippedImage", mask_h)
	_, ch_rt := engine.transform_get_or_add_comp(child_img_h, engine.RectTransform)
	ch_rt.anchor_min = {0, 0}
	ch_rt.anchor_max = {0, 0}
	ch_rt.pivot = {0, 0}
	ch_rt.anchored_position = {-50, 50, 0} // canvas x = 50..350, y = 150..250
	ch_rt.size_delta = {300, 100}
	_, _ = engine.transform_get_or_add_comp(child_img_h, engine.CanvasRenderer)
	_, ch_img := engine.transform_get_or_add_comp(child_img_h, haati_ui.Image)
	ch_img.color = {1, 1, 1, 1}
	ch_img.raycast_target = true

	// Collect graphics in Game view: verify scissor rect + 0.5 alpha cascade!
	view := engine.render_view_make(linalg.MATRIX4F32_IDENTITY, linalg.MATRIX4F32_IDENTITY, 1000, 1000, ~u32(0))
	view.kind = .Game
	cmds := make([dynamic]engine.Render_Command, context.temp_allocator)
	engine.canvas_collect_graphics(view, &cmds)
	testing.expect(t, len(cmds) >= 1, "clipped image must emit draw command")
	dq, is_dq := cmds[0].variant.(engine.Draw_Quad)
	testing.expect(t, is_dq, "UI command must be Draw_Quad")
	testing.expect(t, dq.has_scissor, "RectMask2D child must carry GPU scissor flag")
	testing.expect_value(t, dq.scissor_rect, [4]i32{100, 700, 200, 200}) // y_top=300 -> 1000-300=700
	testing.expect(t, abs(dq.color.a - 0.5) < 1e-3, "CanvasGroup alpha=0.5 must cascade to Draw_Quad")

	// Raycast test: inside mask (x=150, y_down=800 -> canvas y=200) hits; outside mask (x=70, y_down=800) misses!
	hit_in := engine.canvas_raycast({150, 800}, {1000, 1000})
	testing.expect_value(t, hit_in, child_img_h)
	hit_out := engine.canvas_raycast({70, 800}, {1000, 1000})
	testing.expect_value(t, hit_out, engine.Transform_Handle{})

	// CanvasGroup blocks_raycasts = false must let raycast pass straight through
	cg.blocks_raycasts = false
	hit_blocked := engine.canvas_raycast({150, 800}, {1000, 1000})
	testing.expect_value(t, hit_blocked, engine.Transform_Handle{})
	cg.blocks_raycasts = true

	// 3. Slider + Toggle behavior
	slider_h := engine.transform_new("VolumeSlider", canvas_a)
	_, sl_rt := engine.transform_get_or_add_comp(slider_h, engine.RectTransform)
	sl_rt.anchor_min = {0, 0}; sl_rt.anchor_max = {0, 0}; sl_rt.pivot = {0.5, 0.5}
	sl_rt.anchored_position = {400, 500, 0}; sl_rt.size_delta = {200, 24}
	fill_h := engine.transform_new("Fill", slider_h)
	_, fill_rt := engine.transform_get_or_add_comp(fill_h, engine.RectTransform)
	handle_h := engine.transform_new("Handle", slider_h)
	_, handle_rt := engine.transform_get_or_add_comp(handle_h, engine.RectTransform)
	_, sl := engine.transform_get_or_add_comp(slider_h, haati_ui.Slider)
	sl.min_value = 0; sl.max_value = 10; sl.whole_numbers = true
	sl.fill_rect = engine.Ref_Local{handle = engine.Handle(fill_h)}
	sl.handle_rect = engine.Ref_Local{handle = engine.Handle(handle_h)}
	testing.expect(t, haati_ui.slider_set_value(sl, 4.6), "slider_set_value must accept new value")
	testing.expect_value(t, sl.value, f32(5.0)) // rounded whole_numbers
	testing.expect(t, abs(fill_rt.anchor_max.x - 0.5) < 1e-4, "slider must sync fill_rect anchor_max.x")
	testing.expect(t, abs(handle_rt.anchor_min.x - 0.5) < 1e-4, "slider must sync handle_rect anchor_min.x")
	_ = haati_ui.slider_step(sl, 1)
	testing.expect_value(t, sl.value, f32(6.0))

	toggle_h := engine.transform_new("MuteToggle", canvas_a)
	_, tg_rt := engine.transform_get_or_add_comp(toggle_h, engine.RectTransform)
	tg_rt.anchor_min = {0, 0}; tg_rt.anchor_max = {0, 0}; tg_rt.pivot = {0.5, 0.5}
	tg_rt.anchored_position = {700, 500, 0}; tg_rt.size_delta = {40, 40}
	chk_h := engine.transform_new("Checkmark", toggle_h)
	_, chk_cr := engine.transform_get_or_add_comp(chk_h, engine.CanvasRenderer)
	_, tg := engine.transform_get_or_add_comp(toggle_h, haati_ui.Toggle)
	tg.checkmark = engine.Ref_Local{handle = engine.Handle(chk_h)}
	testing.expect(t, haati_ui.toggle_set_is_on(tg, true), "toggle_set_is_on must flip to true")
	testing.expect(t, chk_cr.enabled, "checkmark CanvasRenderer must enable when toggle is_on")
	testing.expect(t, haati_ui.toggle_set_is_on(tg, false), "toggle_set_is_on must flip to false")
	testing.expect(t, !chk_cr.enabled, "checkmark CanvasRenderer must disable when toggle is off")

	// 4. 2D Spatial Navigation scoped per Canvas (2x2 grid on Canvas A, isolated from Canvas B)
	btn_bl := engine.transform_new("BtnBL", canvas_a)
	_, bl_rt := engine.transform_get_or_add_comp(btn_bl, engine.RectTransform)
	bl_rt.anchor_min = {0, 0}; bl_rt.anchor_max = {0, 0}; bl_rt.pivot = {0.5, 0.5}
	bl_rt.anchored_position = {400, 200, 0}; bl_rt.size_delta = {100, 40}
	_, _ = engine.transform_get_or_add_comp(btn_bl, haati_ui.Button)

	btn_br := engine.transform_new("BtnBR", canvas_a)
	_, br_rt := engine.transform_get_or_add_comp(btn_br, engine.RectTransform)
	br_rt.anchor_min = {0, 0}; br_rt.anchor_max = {0, 0}; br_rt.pivot = {0.5, 0.5}
	br_rt.anchored_position = {700, 200, 0}; br_rt.size_delta = {100, 40}
	_, _ = engine.transform_get_or_add_comp(btn_br, haati_ui.Button)

	// Separate Canvas B with a button that must NEVER steal Canvas A focus
	canvas_b := engine.transform_new("CanvasB", root)
	_, cv_b := engine.transform_get_or_add_comp(canvas_b, engine.Canvas)
	cv_b.sort_order = 1
	btn_other := engine.transform_new("BtnOtherCanvas", canvas_b)
	_, _ = engine.transform_get_or_add_comp(btn_other, engine.RectTransform)
	_, _ = engine.transform_get_or_add_comp(btn_other, haati_ui.Button)

	cands := make([dynamic]haati_ui.UI_Nav_Candidate, context.temp_allocator)
	haati_ui.ui_collect_canvas_nav_candidates(engine.ctx_world(), slider_h, &cands)
	testing.expect_value(t, len(cands), 4) // slider_h, toggle_h, btn_bl, btn_br — NOT btn_other!
	for c in cands {
		testing.expect(t, c.node != btn_other, "per-canvas nav must exclude widgets from other canvases")
	}

	// Grid layout in canvas Y-up:
	//   Top row (y=500):    slider_h (x=400), toggle_h (x=700)
	//   Bottom row (y=200): btn_bl   (x=400), btn_br   (x=700)
	testing.expect_value(t, haati_ui.ui_spatial_nav_pick(cands[:], slider_h, {1, 0}), toggle_h)  // Right -> toggle
	testing.expect_value(t, haati_ui.ui_spatial_nav_pick(cands[:], toggle_h, {0, 1}), btn_br)    // Down  -> btn_br
	testing.expect_value(t, haati_ui.ui_spatial_nav_pick(cands[:], btn_br,   {-1, 0}), btn_bl)   // Left  -> btn_bl
	testing.expect_value(t, haati_ui.ui_spatial_nav_pick(cands[:], btn_bl,   {0, -1}), slider_h) // Up    -> slider
	// Wrap around Right edge -> back to left column
	testing.expect_value(t, haati_ui.ui_spatial_nav_pick(cands[:], toggle_h, {1, 0}), slider_h)
}
