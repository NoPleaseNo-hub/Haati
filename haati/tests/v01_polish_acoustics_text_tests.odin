package tests

// =============================================================================
// v0.1 Release Polish, Audio Acoustics/Mixer, Dual-Color/Rich Text & Physics
// Edge-Case Regression Suite (`v01_polish_acoustics_text_tests.odin`)
// =============================================================================

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import engine "haati:engine"
import catalog "haati:engine/catalog"
import core "haati:engine/core"
import crash_journal "haati:engine/crash_journal"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import input "haati:engine/input"
import ow "haati:engine/overwatch_ipc"
import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import fe "haati:editor/file_explorer"
import mat_studio "haati:editor/material_studio"
import intel "haati:editor/odin_intel"
import odin_fmt "haati:editor/odin_intel/format"
import undo "haati:editor/undo"
import vs "haati:editor/visual_script"
import wnd "haati:editor/window"
import "haati:engine_editor/asset_pipeline"
import audio "haati:packages/audio"
import cad_csg "haati:packages/cad_csg"
import crig "haati:packages/control_rig"
import motion "haati:packages/motion"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"
import text "haati:packages/text"
import common "common"

// 1. VM `.Exec_Legacy_Chain` continuation + `For_Loop.Index` blackboard sync.
@(test)
test_v01_vm_for_loop_legacy_body_and_completed_continuation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Lift a real `.For_Loop` whose body mutates a string variable (forcing `.Exec_Legacy_Chain`
	// in the VM) followed by `st.sum_idx = st.sum_idx + 1`, then wire `For_Loop.Index` directly
	// into the adder so the legacy evaluator MUST read the live VM loop index from `bb.loop_indices`!
	src := `package v01_vm_loop_test

Loop_State :: struct {
	label:     string,
	sum_idx:   i32,
	step_in:   i32,
	completed: i32,
}

@(event = "init")
on_init :: proc(st: ^Loop_State) {
	for _ in 0 ..< 4 {
		st.label = "ran_body"
		st.sum_idx = st.sum_idx + st.step_in
	}
	st.completed = 7
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, ok_l := engine.vg_lift_odin_source_to_graph(&g, src, "v01_vm_loop_test", context.temp_allocator)
	testing.expectf(t, ok_l && len(diags) == 0, "loop test script must lift cleanly (ok=%v diags=%d)", ok_l, len(diags))

	for_uid := 0
	set_sum_uid := 0
	for n in g.nodes {
		if n.kind == .For_Loop do for_uid = n.uid
		if n.kind == .Set_Variable && n.var_name == "sum_idx" do set_sum_uid = n.uid
	}
	testing.expect(t, for_uid != 0, "for _ in 0 ..< 4 must lift into a real .For_Loop node")
	testing.expect(t, set_sum_uid != 0, "Set_Variable(sum_idx) node must exist")

	// Redirect `step_in` input pin on the lifted expr/add node to `For_Loop.Index` (output pin 1)
	// so the legacy chain MUST read the live VM loop index from `bb.loop_indices` (0+1+2+3 = 6)!
	rewired := false
	for &n in g.nodes {
		for p, pi in n.inputs {
			if p.name == "step_in" {
				// Clear any bound_expr / existing wire to this pin and wire For_Loop.Index directly.
				if p.bound_expr != "" {
					delete(p.bound_expr)
					n.inputs[pi].bound_expr = ""
				}
				for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
					if g.wires[wi].to_uid == n.uid && g.wires[wi].to_pin == pi {
						ordered_remove(&g.wires, wi)
					}
				}
				append(&g.wires, engine.VG_Wire{from_uid = for_uid, from_pin = 1, to_uid = n.uid, to_pin = pi})
				rewired = true
				break
			}
		}
		if rewired do break
	}
	testing.expect(t, rewired, "step_in input pin must be rewired to For_Loop.Index")

	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_eval_event_live(&g, &bb, {}, 1.0 / 60.0, .Event_Init)

	// Verify both the loop body (0+1+2+3 = 6) and the post-loop continuation (completed = 7) ran!
	sum_val: i32 = -1
	comp_val: i32 = -1
	for v, vi in g.variables {
		if v.name == "sum_idx" && vi < engine.VG_MAX_VARS {
			sum_val = bb.slots[vi].val_int
		} else if v.name == "completed" && vi < engine.VG_MAX_VARS {
			comp_val = bb.slots[vi].val_int
		}
	}
	testing.expectf(t, sum_val == 6, "For_Loop with legacy string body must execute all 4 iterations with synced Index (sum_idx=%d, expected 6)", sum_val)
	testing.expectf(t, comp_val == 7, "For_Loop must continue to Completed branch after legacy body (completed=%d, expected 7)", comp_val)
}

// 2. Audio real streaming probe (`probe_file_summary`), Bus Mute/Solo/Reset & WorldSDF Air Acoustics.
@(test)
test_v01_audio_probe_buses_and_world_sdf_air_acoustics :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	audio.audio_force_deviceless()
	_ = audio.mixer_init_headless()

	// A. Real WAV duration probe (1.50 s mono 16-bit PCM @ 44100 Hz — must NEVER guess 30s!)
	sys_tmp, _ := os.temp_dir(context.temp_allocator)
	tmp_dir, _ := filepath.join({sys_tmp, "haati_test_audio_probe_v01"}, context.temp_allocator)
	_ = os.make_directory(tmp_dir)
	wav_path, _ := filepath.join({tmp_dir, "tone_1500ms.wav"}, context.temp_allocator)
	defer {
		_ = os.remove(wav_path)
		_ = os.remove(tmp_dir)
	}

	sr :: u32(44100)
	samples :: u32(66150) // exact 1.500 s
	data_bytes := samples * 2
	wav := make([]u8, 44 + int(data_bytes), context.temp_allocator)
	copy(wav[0:4], "RIFF")
	endian.put_u32(wav[4:8], .Little, 36 + data_bytes)
	copy(wav[8:12], "WAVE")
	copy(wav[12:16], "fmt ")
	endian.put_u32(wav[16:20], .Little, 16)
	endian.put_u16(wav[20:22], .Little, 1) // PCM
	endian.put_u16(wav[22:24], .Little, 1) // Mono
	endian.put_u32(wav[24:28], .Little, sr)
	endian.put_u32(wav[28:32], .Little, sr * 2)
	endian.put_u16(wav[32:34], .Little, 2)
	endian.put_u16(wav[34:36], .Little, 16)
	copy(wav[36:40], "data")
	endian.put_u32(wav[40:44], .Little, data_bytes)
	for i in 0 ..< int(samples) {
		v := i16(math.sin(f64(i) * 2.0 * math.PI * 440.0 / f64(sr)) * 16000.0)
		endian.put_i16(wav[44 + i * 2 : 46 + i * 2], .Little, v)
	}
	werr := os.write_entire_file(wav_path, wav)
	testing.expect(t, werr == nil, "write synthetic 1.5s wav")

	probe := audio.probe_file_summary(wav_path)
	testing.expect(t, probe.ok, "probe_file_summary must succeed on valid WAV")
	testing.expect(t, abs(probe.duration_sec - 1.5) < 0.08, "probed WAV duration must be ~1.50s (never guessed from file size)")
	testing.expect_value(t, probe.sample_rate, int(sr))
	testing.expect_value(t, probe.channels, 1)
	max_bar := f32(0)
	for b in probe.waveform do if b > max_bar do max_bar = b
	testing.expect(t, max_bar > 0.3, "probed waveform bars must reflect real PCM signal amplitude")

	// B. Audio Mixer Bus Mute / Solo / Reset semantics
	audio.audio_buses_reset_mix()
	defer audio.audio_buses_reset_mix()
	testing.expect(t, abs(audio.audio_bus_effective_gain(.SFX) - 1.0) < 1e-4, "fresh SFX bus gain is 1.0")
	audio.audio_bus_set_mute(.SFX, true)
	testing.expect_value(t, audio.audio_bus_effective_gain(.SFX), f32(0.0))
	audio.audio_bus_set_mute(.SFX, false)
	audio.audio_bus_set_solo(.Music, true)
	testing.expect(t, audio.audio_bus_effective_gain(.Music) > 0.99, "soloed Music bus stays audible")
	testing.expect_value(t, audio.audio_bus_effective_gain(.SFX), f32(0.0))
	audio.audio_bus_set_mute(.Master, true)
	testing.expect_value(t, audio.audio_bus_effective_gain(.Music), f32(0.0))
	audio.audio_buses_reset_mix()
	testing.expect(t, !audio.audio_bus_any_solo() && !audio.audio_bus_is_muted(.Master), "reset mix clears mute/solo")

	// C. WorldSDF Air Acoustics: open field vs solid thick wall vs doorway diffraction vs enclosed room
	open_ray :: proc(origin, dir: [3]f32, max_dist: f32) -> bool { return false }
	open_sdf :: proc(p: [3]f32) -> f32 { return 50.0 }

	ac_open := audio.audio_evaluate_air_acoustics({0, 0, 0}, {0, 0, 10}, true, true, open_ray, open_sdf)
	testing.expect(t, ac_open.occlusion < 0.01, "open air has zero occlusion")
	testing.expect(t, ac_open.room_enclosure < 0.01, "open air has zero room enclosure")
	testing.expect(t, ac_open.air_absorption_hz < 20000.0 && ac_open.air_absorption_hz > 14000.0, "10m air absorption gently rolls off extreme treble")

	// Thick sealed wall (every ray blocked, SDF solid inside)
	sealed_ray :: proc(origin, dir: [3]f32, max_dist: f32) -> bool { return true }
	sealed_sdf :: proc(p: [3]f32) -> f32 { return -0.5 }

	ac_sealed := audio.audio_evaluate_air_acoustics({0, 0, 0}, {0, 0, 6}, true, true, sealed_ray, sealed_sdf)
	testing.expect(t, ac_sealed.occlusion > 0.85, "thick sealed wall must strongly occlude")
	testing.expect(t, ac_sealed.diffraction < 0.01, "sealed wall with no open doorway has zero diffraction")
	testing.expect(t, ac_sealed.room_enclosure > 0.65, "enclosed solid walls raise room enclosure")

	// Doorway pillar: blocks direct centerline |x| < 1.0 around z=3, open air around x >= 1.2!
	pillar_ray :: proc(origin, dir: [3]f32, max_dist: f32) -> bool {
		// Check if ray intersects a 2m wide wall segment at z = 3, x in [-1, 1]
		if abs(dir.z) < 1e-4 do return false
		tz := (3.0 - origin.z) / dir.z
		if tz <= 0.0 || tz >= max_dist do return false
		hit_x := origin.x + dir.x * tz
		return abs(hit_x) <= 1.0
	}
	pillar_sdf :: proc(p: [3]f32) -> f32 {
		dx := max(abs(p.x) - 1.0, f32(0.0))
		dz := max(abs(p.z - 3.0) - 0.25, f32(0.0))
		if dx == 0 && dz == 0 do return -0.25
		return math.sqrt(dx * dx + dz * dz)
	}

	ac_door := audio.audio_evaluate_air_acoustics({0, 0, 0}, {0, 0, 6}, true, true, pillar_ray, pillar_sdf)
	testing.expect(t, ac_door.diffraction > 0.35, "open doorway beside obstacle must produce air diffraction")
	testing.expect(t, ac_door.occlusion < ac_sealed.occlusion, "diffracted doorway sound must be less occluded than a sealed bunker wall")
}

// 3. Sleeping-world `_pending_sensor_end` drain & `Rigidbody` child-collider disable rebuild.
@(test)
test_v01_physics_sleeping_sensor_exit_and_child_collider_disable :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := runtime.default_allocator()

	// A. All-sleeping world must still drain `_pending_sensor_end` when a trigger is removed while asleep.
	cfg := sdf.sdf_fast_config()
	cfg.gravity = {0, 0, 0}
	cfg.use_multithreading = false
	cfg.track_contact_events = true
	sw := sdf.sdf_world_create(cfg, alloc)
	defer sdf.sdf_world_destroy(sw, alloc)

	dyn := sdf.sdf_add_sphere(sw, {0, 0, 0}, 0.5, .Dynamic)
	trig := sdf.sdf_add_box(sw, {0, 0, 0}, {1, 1, 1}, body_type = .Static)
	sw.bodies[trig].is_trigger = true

	// Step once awake to enter overlap
	sdf.sdf_world_step(sw, 1.0 / 60.0)
	testing.expect(t, len(sw.sensor_begin) == 1, "sensor_begin fires when overlapping")

	// Force dynamic body to sleep, then remove trigger while world is completely asleep!
	sw.bodies[dyn].sleeping = true
	sw.bodies[dyn].vel = {}
	sw.bodies[dyn].ang_vel = {}
	sdf.sdf_remove_body(sw, trig)
	sdf.sdf_world_step(sw, 1.0 / 60.0)
	testing.expect(t, len(sw.sensor_end) == 1, "all-sleeping world early-out must drain _pending_sensor_end!")

	// B. Disabling all colliders on a Rigidbody must destroy the phantom physics body cleanly.
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer physics3d.physics_shutdown()

	scene_root := engine.Transform_Handle(tc.scene.root.handle)
	root := engine.transform_new("rb_root", scene_root)
	_, rb := engine.transform_get_or_add_comp(root, physics3d.Rigidbody)
	child := engine.transform_new("col_child", root)
	_, bc := engine.transform_get_or_add_comp(child, physics3d.BoxCollider)
	bc.size = {1, 1, 1}

	physics3d.physics_step(1.0 / 60.0)
	testing.expect(t, physics3d.is_body_valid(rb.body), "Rigidbody with enabled child BoxCollider must build a valid body")

	// Disable the child collider -> body must be destroyed on next step (no phantom collider!)
	bc.enabled = false
	physics3d.physics_step(1.0 / 60.0)
	testing.expect(t, !physics3d.is_body_valid(rb.body), "disabling child collider must destroy phantom Rigidbody body")

	// Re-enable -> body rebuilds automatically!
	bc.enabled = true
	physics3d.physics_step(1.0 / 60.0)
	testing.expect(t, physics3d.is_body_valid(rb.body), "re-enabling child collider must rebuild Rigidbody body")
}

// 4. Dual-Color / 4-Corner Gradients & Rich-Text `<color>`/`<gradient>`/`<mark>`/`<b>`/`<i>`/`<u>`/`<s>`.
@(test)
test_v01_dual_color_and_rich_markup_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Tag parser strips markup without losing text and preserves nested styles
	src := "Hi <color=#FF0000>Red</color> <gradient=#00FFFF,#FF00FF>Duo</gradient> <mark=#FFFF0080><b>Hot</b></mark> \\<ok>"
	plain, styles, has_m := text.parse_rich_text(src, context.temp_allocator)
	testing.expect(t, has_m, "parse_rich_text must detect rich markup")
	testing.expect_value(t, plain, "Hi Red Duo Hot <ok>")
	testing.expect_value(t, len(styles), len(plain))
	// "Red" sits at indices 3..5
	testing.expect(t, styles[3].has_color && styles[3].color.r > 0.95 && styles[3].color.g < 0.05, "<color=#FF0000> parsed cleanly")
	// "Duo" sits at indices 7..9
	testing.expect(t, styles[7].has_grad && styles[7].grad_a.g > 0.95 && styles[7].grad_b.r > 0.95, "<gradient> parsed both stops")
	// "Hot" sits at indices 11..13
	testing.expect(t, styles[11].has_mark && .Bold in styles[11].extra_style, "<mark> + <b> combined cleanly")

	// B. Layout with fake monospace backend emits <mark> background quad BEFORE glyphs & preserves corner colors
	fake_guid := engine.Asset_GUID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	fake_backend := text.Backend{
		name = "test_mono",
		metrics = proc(font: engine.Asset_GUID, size_px: f32) -> (text.Line_Metrics, bool) {
			return {ascent = size_px * 0.8, descent = size_px * 0.2, line_gap = 2.0}, true
		},
		glyph = proc(font: engine.Asset_GUID, size_px: f32, r: rune) -> (text.Glyph, bool) {
			return text.Glyph{
				advance = size_px * 0.6,
				size    = {size_px * 0.5, size_px * 0.7},
				offset  = {0, 0},
				uvs     = engine.QUAD_UVS_FULL,
				texture = font,
			}, true
		},
	}

	p := text.Layout_Params{
		font        = fake_guid,
		size        = 20.0,
		horizontal  = .Left,
		vertical    = .Top,
		rich_styles = styles,
	}
	quads := make([dynamic]text.Glyph_Quad, context.temp_allocator)
	lr := text.layout_text(&fake_backend, p, plain, {pos = {0, 0}, size = {500, 100}}, &quads)
	testing.expect(t, lr.ok && len(quads) > 0, "rich text layout must succeed")
	testing.expect(t, quads[0].is_mark_bg, "<mark> highlight background quad must be emitted BEFORE line glyphs so it renders behind text")

	// C. Dual-color corner computation (Vertical & Four-Corner)
	c_top := [4]f32{1, 0, 0, 1}
	c_bot := [4]f32{0, 0, 1, 1}
	cc := text.compute_quad_corner_colors(.Gradient_Vertical, .Per_Glyph, c_top, c_bot, {}, {}, {10, 10}, {20, 20}, {0, 0}, {100, 100})
	// [0]=bl, [1]=br -> bottom color; [2]=tr, [3]=tl -> top color
	testing.expect(t, cc[0] == c_bot && cc[1] == c_bot, "bottom corners get secondary color")
	testing.expect(t, cc[2] == c_top && cc[3] == c_top, "top corners get primary color")
}

// 5. Rebranded `HTPAK001` archive magic & `HTINP001` binary runtime input rebind round-trip.
@(test)
test_v01_htpak_and_htinp_binary_persistence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. HTPAK001 header magic verification
	sys_tmp, _ := os.temp_dir(context.temp_allocator)
	tmp_root, _ := filepath.join({sys_tmp, "haati_test_htpak_v01"}, context.temp_allocator)
	src_dir, _  := filepath.join({tmp_root, "src"}, context.temp_allocator)
	pak_path, _ := filepath.join({tmp_root, "game.pak"}, context.temp_allocator)
	_ = os.make_directory(tmp_root)
	_ = os.make_directory(src_dir)
	defer common.remove_tree(tmp_root)

	f_path, _ := filepath.join({src_dir, "hello.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f_path, transmute([]u8)string("haati_pak_v01"))
	cnt, pok := catalog.pak_pack_directory(src_dir, pak_path)
	testing.expect(t, pok && cnt == 1, "HTPAK001 pack must succeed")
	raw_pak, rerr := os.read_entire_file(pak_path, context.temp_allocator)
	testing.expect(t, rerr == nil && len(raw_pak) >= 8 && string(raw_pak[:8]) == "HTPAK001", "pak header magic must be HTPAK001")

	// B. HTINP001 binary override encode/decode round-trip
	defs := []engine.Input_Action_Def{
		{
			id       = 1,
			occupied = true,
			name     = "Jump",
			chords   = {{kind = .Key, code = u16(input.Key.SPACE)}, {}, {}},
		},
	}
	encoded := engine.input_actions_encode_binary(defs, context.temp_allocator)
	testing.expect(t, len(encoded) >= 8 && string(encoded[:8]) == "HTINP001", "binary input overrides must start with HTINP001")
	out_defs: [engine.HOT_INPUT_MAX_ACTIONS]engine.Input_Action_Def
	out_defs[1] = engine.Input_Action_Def{
		id       = 1,
		occupied = true,
		name     = "Jump",
		chords   = {{kind = .Key, code = u16(input.Key.E)}, {}, {}},
	}
	applied, dok := engine.input_actions_decode_binary(encoded, &out_defs)
	testing.expect(t, dok && applied == 1 && out_defs[1].chords[0].code == u16(input.Key.SPACE), "HTINP001 decode round-trip must override action chord cleanly")
}

// 9. Track D Clean-Machine Scaffold, Binary Scene, Shipping Closure & Engine Lifecycle Smoke Test.
@(test)
test_v01_clean_machine_scaffold_shipping_and_lifecycle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sys_tmp, _ := os.temp_dir(context.temp_allocator)
	tmp_root, _ := filepath.join({sys_tmp, "haati_track_d_v01_smoke"}, context.temp_allocator)
	common.remove_tree(tmp_root)
	_ = os.make_directory_all(tmp_root)
	defer common.remove_tree(tmp_root)

	// A. Scaffold Blank & Sandbox projects: binary HTSCN001 main.scene (zero JSON), ProjectSettings/, v0.1.0, deps: GUIDs.
	blank_dir, berr, bok := engine.project_scaffold_new(tmp_root, "CleanBlank", context.temp_allocator, .Blank_Project)
	testing.expectf(t, bok, "Blank scaffold failed: %s", berr)
	if bok {
		ps_dir, _ := filepath.join({blank_dir, "ProjectSettings"}, context.temp_allocator)
		testing.expect(t, os.is_dir(ps_dir), "Blank project must create ProjectSettings/")
		sc_path, _ := filepath.join({blank_dir, "assets", "scenes", "main.scene"}, context.temp_allocator)
		raw, rerr := os.read_entire_file(sc_path, context.temp_allocator)
		testing.expect(t, rerr == nil && engine.scene_bytes_is_binary(raw), "Blank main.scene must be binary HTSCN001 (zero JSON)")
		sf: engine.SceneFile
		testing.expect(t, engine.scene_file_unmarshal(raw, &sf) == nil, "Blank binary main.scene must decode cleanly")
		defer engine.scene_file_destroy(&sf)
		testing.expectf(t, len(sf.transforms) == 3 && len(sf.components) == 2,
			"Blank main.scene expected 3 transforms & 2 components, got %d & %d", len(sf.transforms), len(sf.components))
		mf_p, _ := filepath.join({blank_dir, "haati.project"}, context.temp_allocator)
		mf_raw, merr := os.read_entire_file(mf_p, context.temp_allocator)
		testing.expect(t, merr == nil && strings.contains(string(mf_raw), `"engine_version": "0.1.0"`), "haati.project must stamp engine_version 0.1.0")
	}

	sb_dir, serr, sok := engine.project_scaffold_new(tmp_root, "CleanSandbox", context.temp_allocator, .Engine_Test_Sandbox)
	testing.expectf(t, sok, "Sandbox scaffold failed: %s", serr)
	if sok {
		sc_path, _ := filepath.join({sb_dir, "assets", "scenes", "main.scene"}, context.temp_allocator)
		raw, rerr := os.read_entire_file(sc_path, context.temp_allocator)
		testing.expect(t, rerr == nil && engine.scene_bytes_is_binary(raw), "Sandbox main.scene must be binary HTSCN001")
		sf: engine.SceneFile
		testing.expect(t, engine.scene_file_unmarshal(raw, &sf) == nil, "Sandbox binary main.scene must decode cleanly")
		defer engine.scene_file_destroy(&sf)
		testing.expectf(t, len(sf.transforms) == 5 && len(sf.components) == 4,
			"Sandbox main.scene expected 5 transforms & 4 components, got %d & %d", len(sf.transforms), len(sf.components))
		summary, sum_ok := engine.scene_extract_summary(raw, context.temp_allocator)
		testing.expect(t, sum_ok && strings.contains(summary, "deps:"), "Sandbox HTSCN001 summary must emit deps: material GUIDs for catalog closure")
		script_p, _ := filepath.join({sb_dir, "assets", "scripts", "sandbox_test.odin"}, context.temp_allocator)
		sraw, srerr := os.read_entire_file(script_p, context.temp_allocator)
		testing.expect(t, srerr == nil && strings.contains(string(sraw), "package cleansandbox_assets_scripts"),
			"Sandbox script must declare package <slug>_assets_scripts")
	}

	// B. Generated engine @(update) dispatchers & editor phase isolation.
	upd_raw, uerr := os.read_entire_file("core_components/app/update_generated.odin", context.temp_allocator)
	testing.expect(t, uerr == nil, "core_components/app/update_generated.odin must exist")
	if uerr == nil {
		upd := string(upd_raw)
		for hook in ([?]string{"eqs_update", "visual_script_runners_tick", "nav_tiled_update", "nav_agents_update", "gpu_vfx_tick"}) {
			testing.expectf(t, strings.contains(upd, hook), "update_generated.odin missing engine @(update) hook %q", hook)
		}
	}
	ph_raw, perr := os.read_entire_file("haati/editor/phases_generated.odin", context.temp_allocator)
	testing.expect(t, perr == nil, "haati/editor/phases_generated.odin must exist")
	if perr == nil {
		ph := string(ph_raw)
		testing.expect(t, !strings.contains(ph, "app.app_init()"), "editor phases_generated.odin must NOT call app.app_init()")
		testing.expect(t, !strings.contains(ph, "app.app_shutdown()"), "editor phases_generated.odin must NOT call app.app_shutdown()")
	}

	// C. Catalog export rejects unimported compiled sources loudly (no silent raw .png/.glb/.glsl shipping).
	unimp_src, _ := filepath.join({tmp_root, "unimp_src"}, context.temp_allocator)
	unimp_out, _ := filepath.join({tmp_root, "unimp_out"}, context.temp_allocator)
	_ = os.make_directory_all(unimp_src)
	raw_png, _ := filepath.join({unimp_src, "unimported.png"}, context.temp_allocator)
	_ = os.write_entire_file(raw_png, transmute([]u8)string("FAKEPNG"))
	cat_p, _ := filepath.join({tmp_root, "unimp_catalog.bin"}, context.temp_allocator)
	cf := catalog.File{
		version = catalog.VERSION,
		assets  = make(map[string]catalog.Entry, 1, context.temp_allocator),
	}
	cf.assets["11111111-2222-4333-8444-555555555555"] = catalog.Entry{
		path     = "unimported.png",
		artifact = "",
	}
	testing.expect(t, catalog.save(&cf, cat_p), "catalog.save must succeed")
	testing.expect(t, !catalog.export_from(cat_p, unimp_out, root = unimp_src),
		"catalog.export_from must fail loudly when a compiled source (.png) has no artifact")

	// D. Layering & plugin hygiene: physics_sdf in core_components/, moonhug_animation unlinked, version 0.1.0.
	testing.expect(t, os.is_dir("core_components/physics_sdf") && !os.is_dir("plugins/physics_sdf"),
		"physics_sdf must live in core_components/physics_sdf")
	testing.expect(t, !os.exists("haati/packages/moonhug_animation"),
		"moonhug_animation must stay unlinked by default")
	ver_raw, verr := os.read_entire_file("haati/version", context.temp_allocator)
	testing.expect(t, verr == nil && strings.trim_space(string(ver_raw)) == "0.1.0",
		"haati/version must be unified at 0.1.0")
}

// 9. Iteration-2 blind-critic fixes: VRM chirality, LookAt zero-sentinel, Event_Rig_Eval VM verify,
//    dotted Haati-KV roundtrip, and keyword/collision-safe project slugs.
@(test)
test_v01_iter2_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. VRM chirality preservation in bone normalization & humanoid mapping.
	l_leg := engine.mesh_normalize_bone_name("J_Bip_L_UpperLeg", context.temp_allocator)
	r_leg := engine.mesh_normalize_bone_name("J_Bip_R_UpperLeg", context.temp_allocator)
	testing.expect(t, l_leg != r_leg && l_leg == "lupperleg" && r_leg == "rupperleg",
		"VRM L_/R_ bone prefixes must preserve chirality")
	vrm_names := [?]string{
		"J_Bip_C_Hips", "J_Bip_C_Spine", "J_Bip_C_Chest", "J_Bip_C_Head",
		"J_Bip_L_UpperLeg", "J_Bip_L_LowerLeg", "J_Bip_L_Foot",
		"J_Bip_R_UpperLeg", "J_Bip_R_LowerLeg", "J_Bip_R_Foot",
		"J_Bip_L_UpperArm", "J_Bip_L_LowerArm", "J_Bip_L_Hand",
		"J_Bip_R_UpperArm", "J_Bip_R_LowerArm", "J_Bip_R_Hand",
	}
	vrm_skel: engine.Skeleton_Data
	vrm_skel.joint_name_hashes, vrm_skel.joint_norm_hashes = engine.skeleton_build_hashes(vrm_names[:], context.temp_allocator)
	vrm_skel.topo_order = make([]u16, len(vrm_names), context.temp_allocator)
	for i in 0 ..< len(vrm_names) do vrm_skel.topo_order[i] = u16(i)
	hmap := crig.humanoid_map_from_skeleton(vrm_skel)
	testing.expect(t, hmap.valid, "VRM skeleton must resolve as valid humanoid")
	testing.expect_value(t, hmap.slots[int(crig.Humanoid_Bone_Slot.Left_Thigh)], i16(4))
	testing.expect_value(t, hmap.slots[int(crig.Humanoid_Bone_Slot.Right_Thigh)], i16(7))
	testing.expect_value(t, hmap.slots[int(crig.Humanoid_Bone_Slot.Left_Hand)], i16(12))
	testing.expect_value(t, hmap.slots[int(crig.Humanoid_Bone_Slot.Right_Hand)], i16(15))

	// B. LookAt disabled `{0,0,0}` sentinel stays disabled across default & canonical scaling.
	def_cf := motion.control_frame_default()
	testing.expect(t, def_cf.look_at_target == [3]f32{0, 0, 0}, "control_frame_default look_at_target must be zero sentinel")
	rig: crig.ControlRig
	crig.reset_ControlRig(&rig)
	testing.expect(t, rig.look_at_target == [3]f32{0, 0, 0}, "reset_ControlRig look_at_target must be zero sentinel")
	crig.control_rig_sanitize(&rig)
	testing.expect(t, rig.look_at_target == [3]f32{0, 0, 0}, "control_rig_sanitize must preserve zero look_at_target sentinel")

	// C. Event_Rig_Eval with Entity (imm=14), Dt (imm=0), and Time (imm=15) passes VM verifier.
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	g.name = strings.clone("rig_verify_test")
	g.domain = .Anim_Motion
	ev_uid := engine.vg_add_node(&g, .Event_Rig_Eval, {}, "rig_verify_test")
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("t_out"), pin_type = .Float})
	set_uid := engine.vg_add_node(&g, .Set_Variable, {}, "t_out")
	append(&g.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 0, to_uid = set_uid, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 3, to_uid = set_uid, to_pin = 1})
	pr_uid := engine.vg_add_node(&g, .Print_String, {})
	append(&g.wires, engine.VG_Wire{from_uid = set_uid, from_pin = 0, to_uid = pr_uid, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 1, to_uid = pr_uid, to_pin = 1})
	prog, _ := engine.vg_vm_ensure_compiled(&g)
	testing.expect(t, prog != nil && prog.verified, "Event_Rig_Eval with wired Entity + Time pins must verify cleanly in VM")

	// D. Haati-KV dotted sub-table key roundtrip (`["foo.bar"]`).
	kv_in := "[\"foo.bar\"]\nval = 42\n\n[\"a.b\".\"c.d\"]\nflag = true\n"
	tlv1, tok1 := catalog.kv_to_tlv(transmute([]u8)kv_in, context.temp_allocator)
	testing.expect(t, tok1 && len(tlv1) > 0, "kv_to_tlv must parse quoted dotted headers")
	kv_out, kok := catalog.tlv_to_kv(tlv1, context.temp_allocator)
	testing.expect(t, kok && len(kv_out) > 0, "tlv_to_kv must serialize dotted sub-table keys")
	tlv2, tok2 := catalog.kv_to_tlv(transmute([]u8)kv_out, context.temp_allocator)
	testing.expect(t, tok2 && len(tlv2) == len(tlv1), "dotted Haati-KV roundtrip must preserve exact TLV structure")
	foo_bar_tlv, fb_ok := catalog.tlv_obj_get_field_raw(tlv2, "foo.bar")
	testing.expect(t, fb_ok && len(foo_bar_tlv) > 0, "dotted key 'foo.bar' must remain a single key after roundtrip")

	// E. Project slug rules: Odin keywords, built-in package collisions, and digit-leading names.
	testing.expect_value(t, engine.project_slug_from_name("struct", context.temp_allocator), "pkg_struct")
	testing.expect_value(t, engine.project_slug_from_name("import", context.temp_allocator), "pkg_import")
	testing.expect_value(t, engine.project_slug_from_name("audio", context.temp_allocator), "proj_audio")
	testing.expect_value(t, engine.project_slug_from_name("123 Test", context.temp_allocator), "p_123_test")
}

@(test)
test_v01_iter3_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// A. `resolve_ref_local_transform` handles direct Transform handles cleanly without CompData cast.
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	tr_h := engine.transform_new("RootBone", engine.Transform_Handle(tc.scene.root.handle))
	testing.expect_value(t, engine.resolve_ref_local_transform(engine.ctx_world(), engine.Handle(tr_h)), tr_h)

	// B. LookAt crossfade & partial-weight `rig_set_control` never pull target toward `{0,0,0}`.
	idle_cf := motion.control_frame_default()
	look_cf := motion.control_frame_default()
	look_cf.look_at_target = {0.0, 1.6, 5.0}
	blended := motion.control_frame_blend(idle_cf, look_cf, 0.25)
	testing.expect_value(t, blended.look_at_target, [3]f32{0.0, 1.6, 5.0})
	testing.expect(t, abs(blended.look_at_weight - 0.25) < 1e-4, "LookAt crossfade must scale look_at_weight instead of lerping position from origin")
	partial_cf := motion.control_frame_default()
	motion.rig_set_control(&partial_cf, .Look_At, {1.0, 1.7, 4.0}, engine.QUAT_IDENTITY, 0.35)
	testing.expect_value(t, partial_cf.look_at_target, [3]f32{1.0, 1.7, 4.0})
	testing.expect(t, abs(partial_cf.look_at_weight - 0.35) < 1e-4, "rig_set_control(.Look_At) must preserve target and apply partial weight")

	// C. Failed `Math_Expr` ternary compile rolls back bytecode (no dangling Jump_If_False imm=0).
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	g.name = strings.clone("math_expr_rollback_test")
	ev_uid := engine.vg_add_node(&g, .Event_Init, {})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("x"), pin_type = .Float})
	me_uid := engine.vg_add_node(&g, .Math_Expr, {}, "x > 0 ? 1.0") // malformed ternary missing `: rhs`
	set_uid := engine.vg_add_node(&g, .Set_Variable, {}, "x")
	append(&g.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 0, to_uid = set_uid, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = me_uid, from_pin = 0, to_uid = set_uid, to_pin = 1})
	prog, _ := engine.vg_vm_ensure_compiled(&g)
	testing.expect(t, prog != nil && prog.verified, "Malformed Math_Expr must roll back cleanly so VM program remains verified")
	if prog != nil {
		for ins in prog.code {
			if ins.op == .Jump_If_False || ins.op == .Jump_If_True {
				testing.expect(t, ins.imm != 0, "VM must not retain unpatched imm=0 jumps after Math_Expr rollback")
			}
		}
	}

	// D. Project slug & validation parity: Odin keywords (`matrix`, `where`, `asm`), `+`, and cmd metachars.
	testing.expect_value(t, engine.project_slug_from_name("matrix", context.temp_allocator), "pkg_matrix")
	testing.expect_value(t, engine.project_slug_from_name("where", context.temp_allocator), "pkg_where")
	testing.expect_value(t, engine.project_slug_from_name("asm", context.temp_allocator), "pkg_asm")
	testing.expect_value(t, engine.project_slug_from_name("My+Game", context.temp_allocator), "my_game")
	_, _, bad_amp := engine.project_validate_new_name("Foo&Bar")
	testing.expect(t, !bad_amp, "project_validate_new_name must reject Windows cmd metachars like '&'")
	_, _, bad_paren := engine.project_validate_new_name("Game (1)")
	testing.expect(t, !bad_paren, "project_validate_new_name must reject parentheses")

	// E. Canonical read-only engine asset classification handles relative & absolute engine paths.
	testing.expect(t, engine.path_is_readonly_engine_asset("packages/essentials/assets/mat.mat"), "relative packages/ path must be read-only")
	testing.expect(t, engine.path_is_readonly_engine_asset("haati/packages/essentials/assets/mat.mat"), "haati/packages/ path must be read-only")
	testing.expect(t, !engine.path_is_readonly_engine_asset("assets/materials/player.mat"), "project assets/ path must be writable")

	// F. `asset_catalog_flush_deferred` always clears deferral flag.
	prev_defer := engine.asset_catalog_defer_writes
	prev_auto := engine.asset_catalog_auto
	engine.asset_catalog_auto = false
	engine.asset_catalog_defer_writes = true
	engine.asset_catalog_flush_deferred()
	testing.expect(t, !engine.asset_catalog_defer_writes, "asset_catalog_flush_deferred must always clear defer_writes")
	engine.asset_catalog_defer_writes = prev_defer
	engine.asset_catalog_auto = prev_auto
}

// 11. Iteration 4 v0.1 critical fixes: POD Hand_Pose_Profile, implicit spring stability,
//     VM Break_Loop stack cleanup, VM lifecycle early return, Math_Expr swizzles/ln/E/trailing tokens,
//     slug "pkg_1" parity, relative read-only asset guards, and case-insensitive extensions.
@(test)
test_v01_iter4_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer {
		test_ctx_end(tc)
		context.user_ptr = nil
	}

	// A. POD Hand_Pose_Profile stores inline name with zero heap allocations/leaks.
	prof: crig.Hand_Pose_Profile
	crig.hand_pose_profile_set_name(&prof, "Tactical_Grip")
	testing.expect_value(t, crig.hand_pose_profile_name(&prof), "Tactical_Grip")

	// B. Implicitly damped `rig_spring_f32` and `rig_spring_vec3` stay bounded at 30 FPS + high stiffness.
	sv: f32 = 0.0
	svel: f32 = 0.0
	vv := [3]f32{0, 0, 0}
	vvel := [3]f32{0, 0, 0}
	for _ in 0 ..< 60 {
		motion.rig_spring_f32(&sv, &svel, 1.0, 2000.0, 40.0, 1.0 / 30.0)
		motion.rig_spring_vec3(&vv, &vvel, {1.0, -2.0, 3.0}, 2000.0, 40.0, 1.0 / 30.0)
	}
	testing.expect(t, !math.is_nan(sv) && !math.is_inf(sv, 0) && abs(sv - 1.0) < 0.05, "rig_spring_f32 must converge stably at 30 FPS with k=2000")
	testing.expect(t, !math.is_nan(vv.x) && !math.is_inf(vv.z, 0) && abs(vv.z - 3.0) < 0.1, "rig_spring_vec3 must converge stably at 30 FPS with k=2000")

	// C. VM nested `For_Loop` + `Break_Loop` cleans `vm_loop_stack` & `bb.loop_indices` and completes outer loop.
	g_loop: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_loop)
	g_loop.name = strings.clone("iter4_break_loop_test")
	append(&g_loop.variables, engine.VG_Var_Decl{name = strings.clone("hits"), pin_type = .Int})
	ev_l := engine.vg_add_node(&g_loop, .Event_Init, {})
	outer := engine.vg_add_node(&g_loop, .For_Loop, {})
	inner := engine.vg_add_node(&g_loop, .For_Loop, {})
	if on := engine.vg_find_node(&g_loop, outer); on != nil {
		on.inputs[1].default_int = 0
		on.inputs[2].default_int = 3
	}
	if inn := engine.vg_find_node(&g_loop, inner); inn != nil {
		inn.inputs[1].default_int = 0
		inn.inputs[2].default_int = 5
	}
	gv_h   := engine.vg_add_node(&g_loop, .Get_Variable, {}, "hits")
	inc_me := engine.vg_add_node(&g_loop, .Math_Expr, {}, "hits + 1")
	set_h  := engine.vg_add_node(&g_loop, .Set_Variable, {}, "hits")
	brk    := engine.vg_add_node(&g_loop, .Break_Loop, {})
	seq_i  := engine.vg_add_node(&g_loop, .Sequence, {})
	append(&g_loop.wires, engine.VG_Wire{from_uid = ev_l, from_pin = 0, to_uid = outer, to_pin = 0})
	append(&g_loop.wires, engine.VG_Wire{from_uid = outer, from_pin = 0, to_uid = inner, to_pin = 0})
	append(&g_loop.wires, engine.VG_Wire{from_uid = inner, from_pin = 0, to_uid = seq_i, to_pin = 0})
	append(&g_loop.wires, engine.VG_Wire{from_uid = seq_i, from_pin = 0, to_uid = set_h, to_pin = 0})
	append(&g_loop.wires, engine.VG_Wire{from_uid = gv_h, from_pin = 0, to_uid = inc_me, to_pin = 0})
	append(&g_loop.wires, engine.VG_Wire{from_uid = inc_me, from_pin = 0, to_uid = set_h, to_pin = 1})
	append(&g_loop.wires, engine.VG_Wire{from_uid = seq_i, from_pin = 1, to_uid = brk, to_pin = 0})
	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	prog_l, _ := engine.vg_vm_ensure_compiled(&g_loop)
	testing.expect(t, prog_l != nil && prog_l.verified, "Nested For_Loop + Break_Loop VM program must verify")
	engine.vg_eval_event_live(&g_loop, &bb, {}, 0.016, .Event_Init)
	testing.expect_value(t, bb.slots[0].val_int, i32(4))
	for li in bb.loop_indices {
		testing.expect(t, !li.active, "No bb.loop_indices slot may remain active after Break_Loop")
	}

	// D. VM lifecycle early `return` inside `if` halts `Sequence` `Then 1` (end-to-end lifted Odin).
	ret_src := `package iter4_early_ret
Ret_State :: struct {
	flag: f32,
	ran:  f32,
}
@(event = "init")
on_init :: proc(st: ^Ret_State) {
	if st.flag > 0 {
		return
	}
	st.ran = 99
}
`
	g_ret: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_ret)
	_, ok_rl := engine.vg_lift_odin_source_to_graph(&g_ret, ret_src, "iter4_early_ret", context.temp_allocator)
	testing.expect(t, ok_rl, "early return script must lift cleanly")
	if fi := engine.vg_find_var_index(&g_ret, "flag"); fi >= 0 {
		g_ret.variables[fi].default_f32 = 1.0
	}
	bb_r: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_r)
	engine.vg_eval_event_live(&g_ret, &bb_r, {}, 0.016, .Event_Init)
	ran_idx := engine.vg_find_var_index(&g_ret, "ran")
	flag_idx := engine.vg_find_var_index(&g_ret, "flag")
	testing.expect(t, ran_idx >= 0 && flag_idx >= 0, "lifted graph must contain flag & ran vars")
	if ran_idx >= 0 && flag_idx >= 0 {
		testing.expect_value(t, bb_r.slots[ran_idx].val_f32, f32(0.0))
		bb_r.slots[flag_idx].val_f32 = 0.0
		engine.vg_eval_event_live(&g_ret, &bb_r, {}, 0.016, .Event_Init)
		testing.expect_value(t, bb_r.slots[ran_idx].val_f32, f32(99.0))
	}

	// E. VM `Math_Expr`: rejects trailing tokens, evaluates `ln(E)` and vector `.x` swizzle.
	g_me: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_me)
	g_me.name = strings.clone("iter4_math_expr_test")
	append(&g_me.variables, engine.VG_Var_Decl{name = strings.clone("v"), pin_type = .Vec3, default_vec3 = {3.0, 4.0, 5.0}})
	append(&g_me.variables, engine.VG_Var_Decl{name = strings.clone("res"), pin_type = .Float})
	ev_m   := engine.vg_add_node(&g_me, .Event_Init, {})
	bad_me := engine.vg_add_node(&g_me, .Math_Expr, {}, "1 + 2 junk")
	ok_me  := engine.vg_add_node(&g_me, .Math_Expr, {}, "ln(E) + v.x")
	gv_v   := engine.vg_add_node(&g_me, .Get_Variable, {}, "v")
	set_m  := engine.vg_add_node(&g_me, .Set_Variable, {}, "res")
	append(&g_me.wires, engine.VG_Wire{from_uid = ev_m, from_pin = 0, to_uid = set_m, to_pin = 0})
	append(&g_me.wires, engine.VG_Wire{from_uid = gv_v, from_pin = 0, to_uid = ok_me, to_pin = 0})
	append(&g_me.wires, engine.VG_Wire{from_uid = ok_me, from_pin = 0, to_uid = set_m, to_pin = 1})
	prog_m, _ := engine.vg_vm_ensure_compiled(&g_me)
	testing.expect(t, prog_m != nil && prog_m.verified, "Math_Expr test program must verify")
	if prog_m != nil {
		testing.expect(t, !(bad_me in prog_m.pure_node_entries), "Trailing tokens in Math_Expr must be rejected cleanly")
	}
	bb_m: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_m)
	engine.vg_eval_event_live(&g_me, &bb_m, {}, 0.016, .Event_Init)
	testing.expect(t, abs(bb_m.slots[1].val_f32 - 4.0) < 1e-4, "ln(E) + v.x must evaluate to 4.0")

	// F. Project slug `"pkg_1"` parity, relative read-only asset guards, and uppercase extensions.
	testing.expect_value(t, engine.project_slug_from_name("pkg_1", context.temp_allocator), "pkg_1")
	testing.expect_value(t, engine.project_slug_from_name("123", context.temp_allocator), "p_123")
	testing.expect(t, engine.path_is_readonly_engine_asset("plugins/cad_csg/assets/a.mat"), "relative plugins/ path must be read-only")
	asset_pipeline.register_builtin_importers()
	testing.expect_value(t, asset_pipeline.importer_for_extension(".PNG"), "texture")
	testing.expect(t, asset_pipeline.is_importable_extension(".GLB"), "uppercase .GLB must be importable")
}

// 12. Iteration 5 v0.1 critical fixes: read-only path exact prefixes & `..` traversal,
//     VM 2-arg math.log / variadic min / invalid lexer ops, lifter u32 literals / local shadowing /
//     math.<const> guard / lifted break in for-loop / inline return after legacy Print_String.
@(test)
test_v01_iter5_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer {
		test_ctx_end(tc)
		context.user_ptr = nil
	}

	// A. `path_is_readonly_engine_asset`: user `assets/packages/...` writable, bare dirs & `..` read-only.
	testing.expect(t, !engine.path_is_readonly_engine_asset("assets/packages/crate.mat"), "user assets/packages/ must be writable")
	testing.expect(t, !engine.path_is_readonly_engine_asset("assets/plugins/hud.scene"), "user assets/plugins/ must be writable")
	testing.expect(t, engine.path_is_readonly_engine_asset("packages"), "bare 'packages' dir must be read-only")
	testing.expect(t, engine.path_is_readonly_engine_asset("haati/packages"), "bare 'haati/packages' dir must be read-only")
	testing.expect(t, engine.path_is_readonly_engine_asset("C:/MyGame/../Haati_Engine/plugins/cad_csg/a.mat"), "uncleaned .. traversal into plugins/ must be read-only")

	// B. VM 2-arg `log(100, 10)`, variadic `min(5, 2, 8)`, and invalid operator `x += 1` rejection.
	g_m: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_m)
	g_m.name = strings.clone("iter5_math_arity")
	append(&g_m.variables, engine.VG_Var_Decl{name = strings.clone("out_log"), pin_type = .Float})
	append(&g_m.variables, engine.VG_Var_Decl{name = strings.clone("out_min"), pin_type = .Float})
	ev_m := engine.vg_add_node(&g_m, .Event_Init, {})
	bad_op := engine.vg_add_node(&g_m, .Math_Expr, {}, "x += 1")
	log_me := engine.vg_add_node(&g_m, .Math_Expr, {}, "log(100.0, 10.0)")
	min_me := engine.vg_add_node(&g_m, .Math_Expr, {}, "min(5.0, 2.0, 8.0)")
	set_l  := engine.vg_add_node(&g_m, .Set_Variable, {}, "out_log")
	set_mn := engine.vg_add_node(&g_m, .Set_Variable, {}, "out_min")
	append(&g_m.wires, engine.VG_Wire{from_uid = ev_m, from_pin = 0, to_uid = set_l, to_pin = 0})
	append(&g_m.wires, engine.VG_Wire{from_uid = log_me, from_pin = 0, to_uid = set_l, to_pin = 1})
	append(&g_m.wires, engine.VG_Wire{from_uid = set_l, from_pin = 0, to_uid = set_mn, to_pin = 0})
	append(&g_m.wires, engine.VG_Wire{from_uid = min_me, from_pin = 0, to_uid = set_mn, to_pin = 1})
	prog_m, _ := engine.vg_vm_ensure_compiled(&g_m)
	testing.expect(t, prog_m != nil && prog_m.verified, "iter5 math arity program must verify")
	if prog_m != nil {
		testing.expect(t, !(bad_op in prog_m.pure_node_entries), "malformed 'x += 1' must be rejected by lexer")
	}
	bb_m: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_m)
	engine.vg_eval_event_live(&g_m, &bb_m, {}, 0.016, .Event_Init)
	testing.expect(t, abs(bb_m.slots[0].val_f32 - 2.0) < 1e-4, "log(100, 10) must equal 2.0")
	testing.expect(t, abs(bb_m.slots[1].val_f32 - 2.0) < 1e-4, "min(5, 2, 8) must equal 2.0")

	// C. Lifter + Tier-1 VM: `u32` literal, lifted `break` inside `for`, early `return` after legacy `hot.print`,
	//    local shadowing & unsupported `math.RAD_PER_DEG` stay lossless (never mis-lifted to 0.0).
	src := `package iter5_lifter
import hot "haati:engine/hot_api"
import "core:math"
Iter5_State :: struct {
	mask:  u32,
	count: i32,
	speed: f32,
	rad:   f32,
	done:  f32,
	ran:   f32,
}
@(event = "init")
on_init :: proc(st: ^Iter5_State) {
	st.mask = 42
	for _ in 0 ..< 10 {
		if st.count >= 3 {
			break
		}
		st.count += 1
	}
	hot.print("after_loop")
	if st.done > 0 {
		return
	}
	st.ran = 99
}
@(event = "tick")
on_tick :: proc(st: ^Iter5_State, dt: f32) {
	speed := 10.0
	st.speed = speed * dt
	st.rad = math.RAD_PER_DEG
}
`
	g_l: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_l)
	_, ok_l := engine.vg_lift_odin_source_to_graph(&g_l, src, "iter5_lifter", context.temp_allocator)
	testing.expect(t, ok_l, "iter5 lifter test script must lift cleanly")
	saw_break := false
	for n in g_l.nodes {
		if n.kind == .Break_Loop do saw_break = true
		if n.kind == .Math_Expr {
			testing.expect(t, !strings.contains(n.math_expr, "RAD_PER_DEG"), "math.RAD_PER_DEG must not lift into Math_Expr")
			testing.expect(t, !strings.contains(n.math_expr, "speed * dt"), "shadowed local 'speed' must not lift into Math_Expr")
		}
	}
	testing.expect(t, saw_break, "break inside lifted for-loop must lift to .Break_Loop")

	if di := engine.vg_find_var_index(&g_l, "done"); di >= 0 {
		g_l.variables[di].default_f32 = 1.0
	}
	bb_l: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_l)
	engine.vg_eval_event_live(&g_l, &bb_l, {}, 0.016, .Event_Init)
	mi := engine.vg_find_var_index(&g_l, "mask")
	ci := engine.vg_find_var_index(&g_l, "count")
	ri := engine.vg_find_var_index(&g_l, "ran")
	if mi >= 0 && ci >= 0 && ri >= 0 {
		testing.expect_value(t, bb_l.slots[mi].val_u64, u64(42))
		testing.expect_value(t, bb_l.slots[ci].val_int, i32(3))
		testing.expect_value(t, bb_l.slots[ri].val_f32, f32(0.0))
	}
}

// 13. Iteration 6 v0.1 critical fixes: Windows path jail verbatim/false-positive safety,
//     VM Vec4 arithmetic/math/typed Value_Decl, lifter #reverse + hex/underscore literals +
//     shadowed tunnel return + rig_eval_get_param round-trip, and NaN/Inf harmonics & quat guards.
@(test)
test_v01_iter6_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer {
		test_ctx_end(tc)
		context.user_ptr = nil
	}

	// A. `path_is_readonly_engine_asset`: no false positives on `C:/MyGame/assets/plugins/hud.scene`;
	//    Windows verbatim prefix (`\\?\`) into engine tree must remain read-only.
	testing.expect(t, !engine.path_is_readonly_engine_asset("C:/MyGame/assets/plugins/hud.scene"), "absolute user assets/plugins/ must NOT be flagged read-only")
	testing.expect(t, !engine.path_is_readonly_engine_asset("C:/MyGame/assets/core_components/x.mat"), "absolute user assets/core_components/ must NOT be flagged read-only")
	when ODIN_OS == .Windows {
		eng_r := engine.engine_root(context.temp_allocator)
		if eng_r != "" {
			verb := strings.concatenate({"\\\\?\\", eng_r, "\\plugins\\cad_csg\\a.mat"}, context.temp_allocator)
			testing.expect(t, engine.path_is_readonly_engine_asset(verb), "Windows verbatim path into engine plugins/ must be read-only")
		}
	}

	// B. Motion NaN/Inf resilience (`rig_damp_*`, `rig_spring_*`, `quat_normalize_xyzw`).
	nan_v := math.nan_f32()
	inf_v := math.inf_f32(1)
	d_res := motion.rig_damp_f32(nan_v, 2.0, 0.1, 0.016)
	testing.expect(t, !math.is_nan(d_res) && abs(d_res - 2.0) < 1e-4, "rig_damp_f32 must recover from NaN cur")
	d_res2 := motion.rig_damp_f32(1.0, nan_v, 0.1, nan_v)
	testing.expect(t, !math.is_nan(d_res2) && abs(d_res2 - 1.0) < 1e-4, "rig_damp_f32 must survive NaN target/dt")
	scur := f32(1.0)
	svel := f32(0.0)
	motion.rig_spring_f32(&scur, &svel, nan_v, nan_v, inf_v, nan_v)
	testing.expect(t, !math.is_nan(scur) && !math.is_inf(scur, 0) && !math.is_nan(svel), "rig_spring_f32 must survive NaN/Inf inputs")
	qn := motion.quat_normalize_xyzw({inf_v, 0, 0, 1})
	testing.expect(t, !math.is_nan(qn.x) && !math.is_nan(qn.w) && abs(qn.w - 1.0) < 1e-5, "quat_normalize_xyzw must return identity for Inf input")

	// C. VM Vec4 ops + typed Value_Decl (`x: f32 = 1; x / 2 == 0.5`) + hex/underscore literals + #reverse + tunnel shadowing.
	src := `package iter6_vm_lift
import "core:math"
import "core:math/linalg"
import motion "haati:packages/motion"

Iter6_State :: struct {
	mask:  u32,
	big:   i32,
	speed: f32,
	half:  f32,
	c_out: [4]f32,
	rev_ok: i32,
	p_out: f32,
}

@(event = "init")
on_init :: proc(st: ^Iter6_State) {
	st.mask = 0xFF
	st.big = 1_000_000
	x: f32 = 1
	st.half = x / 2
	c := [4]f32{2.0, 4.0, 6.0, 8.0}
	st.c_out = linalg.lerp([4]f32{0, 0, 0, 0}, c * 0.5, 0.5)
	#reverse for _ in 0 ..< 3 {
		st.rev_ok += 1
	}
}

@(bp_tunnel)
shadow_ret :: proc(st: ^Iter6_State) -> f32 {
	speed := 10.0
	return speed
}

@(rig_eval)
eval_param_rt :: proc(st: ^Iter6_State, user_data: rawptr) {
	st.p_out = motion.rig_eval_get_param(user_data, "lean", f32(0.75))
}
`
	g6: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g6)
	_, ok6 := engine.vg_lift_odin_source_to_graph(&g6, src, "iter6_vm_lift", context.temp_allocator)
	testing.expect(t, ok6, "iter6 test script must lift cleanly")
	saw_rev := false
	saw_rig_param := false
	shadow_verbatim := false
	for n in g6.nodes {
		if n.kind == .For_Loop && n.loop_reverse do saw_rev = true
		if n.kind == .Rig_Get_Blend_Param && n.action_name == "lean" do saw_rig_param = true
		if n.kind == .Custom_Proc_Entry && n.hot_proc_target == "shadow_ret" && n.proc_use_odin_body do shadow_verbatim = true
	}
	testing.expect(t, saw_rev, "#reverse for range must lift with loop_reverse = true")
	testing.expect(t, saw_rig_param, "motion.rig_eval_get_param with f32(0.75) must lift cleanly to .Rig_Get_Blend_Param")
	testing.expect(t, shadow_verbatim, "bp_tunnel returning shadowed local 'speed' must preserve verbatim body")

	bb6: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb6)
	engine.vg_eval_event_live(&g6, &bb6, {}, 0.016, .Event_Init)
	mi := engine.vg_find_var_index(&g6, "mask")
	bi := engine.vg_find_var_index(&g6, "big")
	hi := engine.vg_find_var_index(&g6, "half")
	ci := engine.vg_find_var_index(&g6, "c_out")
	ri := engine.vg_find_var_index(&g6, "rev_ok")
	if mi >= 0 && bi >= 0 && hi >= 0 && ci >= 0 && ri >= 0 {
		testing.expect_value(t, bb6.slots[mi].val_u64, u64(0xFF))
		testing.expect_value(t, bb6.slots[bi].val_int, i32(1000000))
		testing.expect(t, abs(bb6.slots[hi].val_f32 - 0.5) < 1e-4, "typed x: f32 = 1; x / 2 must be 0.5")
		cv := bb6.slots[ci].val_vec4
		testing.expect(t, abs(cv.x - 0.5) < 1e-4 && abs(cv.y - 1.0) < 1e-4 && abs(cv.z - 1.5) < 1e-4 && abs(cv.w - 2.0) < 1e-4, "Vec4 mul + lerp must preserve all 4 components")
		testing.expect_value(t, bb6.slots[ri].val_int, i32(3))
	}
}

// 14. Iteration 7 v0.1 critical fixes: Motion NaN/Inf wrap + stale event clear + Ping_Pong bounce,
//     ControlRig Inf scrubbing, Lifter custom event proc preservation + double-quoted tags + integer `/`
//     guard, and VM Vec3/Vec3 div + scalar broadcast + u64 unsigned compare + f64 precision.
@(test)
test_v01_iter7_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer {
		test_ctx_end(tc)
		context.user_ptr = nil
	}

	// A. Motion wrap NaN/Inf guard + empty-clip event clear + Ping_Pong bounce events.
	nan_v := math.nan_f32()
	inf_v := math.inf_f32(1)
	wt1, ww1 := motion.motion_wrap_time(nan_v, 1.0, .Loop)
	wt2, ww2 := motion.motion_wrap_time(inf_v, 1.0, .Ping_Pong)
	wt3, ww3 := motion.motion_wrap_time(0.5, nan_v, .Loop)
	testing.expect(t, !math.is_nan(wt1) && wt1 == 0 && !ww1, "motion_wrap_time must reject NaN t")
	testing.expect(t, !math.is_nan(wt2) && wt2 == 0 && !ww2, "motion_wrap_time must reject Inf t")
	testing.expect(t, !math.is_nan(wt3) && wt3 == 0 && !ww3, "motion_wrap_time must reject NaN duration")

	ev_buf := make([dynamic]motion.Motion_Event_Desc, context.temp_allocator)
	append(&ev_buf, motion.Motion_Event_Desc{time = 0.25, tag_hash = 123})
	empty_clip := motion.Motion_Clip{duration = 1.0, wrap = .Loop}
	motion.motion_clip_collect_events(&empty_clip, 0.0, 0.5, false, &ev_buf, false)
	testing.expect_value(t, len(ev_buf), 0)

	pp_events := [2]motion.Motion_Event_Desc{
		{time = 0.05, tag_hash = 11},
		{time = 0.95, tag_hash = 22},
	}
	pp_clip := motion.Motion_Clip{duration = 1.0, wrap = .Ping_Pong, events = pp_events[:]}
	motion.motion_clip_collect_events(&pp_clip, 0.90, 0.90, true, &ev_buf, false)
	testing.expect(t, len(ev_buf) == 1 && ev_buf[0].tag_hash == 22, "Ping_Pong bounce off duration must collect 0.95 event")
	motion.motion_clip_collect_events(&pp_clip, 0.10, 0.10, true, &ev_buf, true)
	testing.expect(t, len(ev_buf) == 1 && ev_buf[0].tag_hash == 11, "Ping_Pong bounce off 0 must collect 0.05 event")

	// B. ControlRig Inf scrubbing while preserving intentional `rotation_weight == 0.0`.
	ctrl := crig.Rig_Control{
		position        = {inf_v, 0, 0},
		rotation        = {inf_v, 0, 0, 1},
		scale           = inf_v,
		color           = {1, inf_v, 1, 1},
		rotation_weight = 0.0,
	}
	crig.control_rig_sanitize_control(&ctrl, {0, 1, 0}, .Cube, {1, 1, 1, 1}, 0.2)
	testing.expect(t, !math.is_inf(ctrl.position.x, 0) && abs(ctrl.position.y - 1.0) < 1e-5, "Inf position must reset to default")
	testing.expect(t, !math.is_inf(ctrl.rotation.x, 0) && abs(ctrl.rotation.w - 1.0) < 1e-5, "Inf rotation must reset to identity")
	testing.expect(t, !math.is_inf(ctrl.scale, 0) && abs(ctrl.scale - 0.2) < 1e-5, "Inf scale must reset to default")
	testing.expect(t, !math.is_inf(ctrl.color.g, 0), "Inf color channel must reset to default")
	testing.expect_value(t, ctrl.rotation_weight, f32(0.0))
	ctrl.rotation_weight = inf_v
	crig.control_rig_sanitize_control(&ctrl, {0, 1, 0}, .Cube, {1, 1, 1, 1}, 0.2)
	testing.expect_value(t, ctrl.rotation_weight, f32(1.0))

	// C. Lifter + VM: custom event/rig_eval proc names, double-quoted tags, integer `/`, Vec3/Vec3 div,
	//    scalar+Vec3 broadcast, u64 unsigned comparison, and f64 precision preservation.
	src := `package iter7_vm_lift
Iter7_State :: struct {
	score:   i32 ` + "`" + `default:"1_000"` + "`" + `,
	int_q:   i32,
	v_div:   [3]f32,
	v_bcast: [3]f32,
	big_u:   u64,
	u_gt:    bool,
	hi_d:    f64,
}

@(event = "init")
my_custom_init :: proc(st: ^Iter7_State) {
	st.int_q = 7 / 2
	st.v_div = [3]f32{10.0, 20.0, 30.0} / [3]f32{2.0, 4.0, 5.0}
	st.v_bcast = 2.0 + [3]f32{1.0, 2.0, 3.0}
	st.big_u = 10_000_000_000_000_000_000
	st.u_gt = st.big_u > 1
	st.hi_d = f64(16777216.0) + f64(1.0)
}

@(rig_eval)
my_custom_rig_eval :: proc(st: ^Iter7_State, user_data: rawptr) {
	_ = st
	_ = user_data
}
`
	g7: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g7)
	_, ok7 := engine.vg_lift_odin_source_to_graph(&g7, src, "iter7_vm_lift", context.temp_allocator)
	testing.expect(t, ok7, "iter7 test script must lift cleanly")
	saw_init_name := false
	saw_rig_name := false
	for n in g7.nodes {
		if n.kind == .Event_Init && n.hot_proc_target == "my_custom_init" do saw_init_name = true
		if n.kind == .Event_Rig_Eval && n.hot_proc_target == "my_custom_rig_eval" do saw_rig_name = true
		if n.kind == .Math_Expr {
			testing.expect(t, !strings.contains(n.math_expr, "7 / 2"), "integer 7 / 2 must not lift to f32 Math_Expr")
		}
	}
	testing.expect(t, saw_init_name, "custom @(event=\"init\") proc name must be preserved in hot_proc_target")
	testing.expect(t, saw_rig_name, "custom @(rig_eval) proc name must be preserved in hot_proc_target")
	if si := engine.vg_find_var_index(&g7, "score"); si >= 0 {
		testing.expect_value(t, g7.variables[si].default_int, i32(1000))
	}

	bb7: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb7)
	engine.vg_eval_event_live(&g7, &bb7, {}, 0.016, .Event_Init)
	qi := engine.vg_find_var_index(&g7, "int_q")
	di := engine.vg_find_var_index(&g7, "v_div")
	bi := engine.vg_find_var_index(&g7, "v_bcast")
	ui := engine.vg_find_var_index(&g7, "u_gt")
	fi := engine.vg_find_var_index(&g7, "hi_d")
	if qi >= 0 && di >= 0 && bi >= 0 && ui >= 0 && fi >= 0 {
		testing.expect_value(t, bb7.slots[qi].val_int, i32(3))
		vd := bb7.slots[di].val_vec3
		testing.expect(t, abs(vd.x - 5.0) < 1e-4 && abs(vd.y - 5.0) < 1e-4 && abs(vd.z - 6.0) < 1e-4, "Vec3 / Vec3 must divide element-wise")
		vb := bb7.slots[bi].val_vec3
		testing.expect(t, abs(vb.x - 3.0) < 1e-4 && abs(vb.y - 4.0) < 1e-4 && abs(vb.z - 5.0) < 1e-4, "f32 + Vec3 must broadcast scalar to all components")
		testing.expect(t, bb7.slots[ui].val_bool, "high-bit u64 > 1 must compare unsigned")
		testing.expect(t, bb7.slots[fi].val_f64 == f64(16777217.0), "f64 arithmetic must preserve 53-bit precision")
	}
}

@(test)
test_v01_iter8_critical_fixes :: proc(t: ^testing.T) {
	nan_v := math.nan_f32()
	inf_v := math.inf_f32(1)

	// A. Engine root overlap & `--no-project` boot flag
	er := engine.engine_root(context.temp_allocator)
	if er != "" {
		testing.expect(t, engine.path_overlaps_engine_root(er), "engine_root itself must overlap")
		testing.expect(t, !engine.project_is_valid_dir(er), "engine_root must not validate as a game project")
		if sub, serr := filepath.join({er, "haati"}, context.temp_allocator); serr == nil {
			testing.expect(t, engine.path_overlaps_engine_root(sub), "subdirectory inside engine_root must overlap")
			testing.expect(t, !engine.project_is_valid_dir(sub), "subdirectory inside engine_root must not validate as a game project")
		}
		if par := filepath.dir(er); par != "" && par != er {
			testing.expect(t, engine.path_overlaps_engine_root(par), "ancestor of engine_root must overlap")
		}
	}
	_, hub_np := engine.editor_boot_resolve_roots({"--no-project"})
	testing.expect(t, hub_np, "--no-project must force Project Hub / engine-only mode")

	// B. Motion clock Ping_Pong + NaN/Inf resilience + Runtime solver NaN dt guards
	pp_dir: i8 = 1
	nt, bw, _, _ := motion.motion_advance_clip_clock(0.9, 0.2, 1.0, .Ping_Pong, &pp_dir)
	testing.expect(t, bw && pp_dir == -1 && abs(nt - 0.9) < 1e-4, "Ping_Pong must bounce cleanly off duration and flip dir=-1")
	nt2, _, _, _ := motion.motion_advance_clip_clock(nt, 0.2, 1.0, .Ping_Pong, &pp_dir)
	testing.expect(t, pp_dir == -1 && abs(nt2 - 0.7) < 1e-4, "Ping_Pong must step backwards while dir=-1")
	nt_nan, _, _, _ := motion.motion_advance_clip_clock(nan_v, inf_v, 1.0, .Loop, &pp_dir)
	testing.expect_value(t, nt_nan, f32(0.0))

	k0 := [1]engine.F_Curve_Key{{t = 0.0, value = 5.0}}
	tr0 := [1]motion.Motion_Track_Desc{{target_kind = .Control_Float, channel_id = 0, first_key = 0, key_count = 1}}
	c_nan := motion.Motion_Clip{kind = .Control_Rig_Sequence, duration = 1.0, tracks = tr0[:], keys = k0[:]}
	cf := motion.control_frame_default()
	cf.pelvis_pos.x = 1.25
	motion.motion_clip_sample(&c_nan, nil, nan_v, nil, nil, nil, nil, &cf)
	testing.expect_value(t, cf.pelvis_pos.x, f32(1.25))

	crig.procedural_locomotion_tick(nan_v)
	crig.spring_bone_tick(nan_v)
	crig.hand_pose_driver_tick(nan_v)

	// C. Lifter `@(bp_tunnel)` integer return literals & 2nd+ Proc_Return pin-type sync
	src8 := `package iter8_vm
Iter8_State :: struct {
	val: i32,
}

@(bp_tunnel)
ret_const_int :: proc(flag: bool) -> (res: i32) {
	if flag {
		return 42
	} else {
		return 7
	}
}
`
	g8: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g8)
	_, ok8 := engine.vg_lift_odin_source_to_graph(&g8, src8, "iter8_vm", context.temp_allocator)
	testing.expect(t, ok8, "iter8 test script must lift cleanly")

	ret_count := 0
	for n in g8.nodes {
		if n.kind == .Proc_Return && n.owner_proc == "ret_const_int" {
			ret_count += 1
			val_i := n.is_pure ? 0 : 1
			testing.expect(t, len(n.inputs) > val_i && n.inputs[val_i].pin_type == .Int, "ALL Proc_Return nodes in @(bp_tunnel) must sync return pin_type=.Int")
			testing.expect(t, n.inputs[val_i].default_int == 42 || n.inputs[val_i].default_int == 7, "integer return literal must populate default_int (not 0)")
		}
	}
	testing.expect_value(t, ret_count, 2)

	// D. VM NaN ordered comparisons, u64/f64 min/max/eq, and local `dt` shadowing
	_make_pure_fn :: proc(g: ^engine.Visual_Graph, name, body: string) -> ^engine.VG_Node {
		uid := engine.vg_add_node(g, .Odin_Function_Node, {}, name)
		fn := engine.vg_find_node(g, uid)
		if fn != nil {
			fn.is_pure = true
			if fn.odin_body != "" do delete(fn.odin_body)
			fn.odin_body = strings.clone(body)
			for &p in fn.inputs {
				if p.name != "" do delete(p.name)
				if p.default_str != "" do delete(p.default_str)
				if p.custom_type_name != "" do delete(p.custom_type_name)
				if p.bound_expr != "" do delete(p.bound_expr)
			}
			for &p in fn.outputs {
				if p.name != "" do delete(p.name)
				if p.default_str != "" do delete(p.default_str)
				if p.custom_type_name != "" do delete(p.custom_type_name)
				if p.bound_expr != "" do delete(p.bound_expr)
			}
			clear(&fn.inputs)
			clear(&fn.outputs)
		}
		return fn
	}

	g_vm: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_vm)
	v_src := `package iter8_vm_direct
S :: struct {
	dt_shad: f32,
}
@(event = "tick")
on_tick :: proc(st: ^S, dt: f32) {
	st.dt_shad = 0.0
}
`
	_, ok_d := engine.vg_lift_odin_source_to_graph(&g_vm, v_src, "iter8_vm_direct", context.temp_allocator)
	testing.expect(t, ok_d, "iter8 direct VM graph must lift")
	fn_dt := _make_pure_fn(&g_vm, "shadow_dt_fn", "dt := f32(9.5)\nreturn dt")
	append(&fn_dt.outputs, engine.VG_Pin_Def{name = strings.clone("out"), pin_type = .Float})
	fn_dt_uid := fn_dt.uid
	tk_uid := 0
	for n in g_vm.nodes {
		if n.kind == .Event_Tick { tk_uid = n.uid; break }
	}
	if tk_uid != 0 {
		set_u := engine.vg_add_node(&g_vm, .Set_Variable, {}, "dt_shad")
		tail_u := tk_uid
		for _ in 0 ..< 8 {
			nxt := 0
			for w in g_vm.wires {
				if w.from_uid == tail_u && w.from_pin == 0 { nxt = w.to_uid; break }
			}
			if nxt == 0 do break
			tail_u = nxt
		}
		append(&g_vm.wires, engine.VG_Wire{from_uid = tail_u, from_pin = 0, to_uid = set_u, to_pin = 0})
		append(&g_vm.wires, engine.VG_Wire{from_uid = fn_dt_uid, from_pin = 0, to_uid = set_u, to_pin = 1})
	}
	bb8: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb8)
	engine.vg_eval_event_live(&g_vm, &bb8, {}, 0.016, .Event_Tick)
	if idx := engine.vg_find_var_index(&g_vm, "dt_shad"); idx >= 0 {
		testing.expect(t, abs(bb8.slots[idx].val_f32 - 9.5) < 1e-4, "local `dt` must shadow event `dt` in VM")
	}

	// Verify NaN ordered comparisons, u64 max, and max(u64)==-1 / i64==f64 via standalone pure Odin_Function_Node VM eval
	if fn := _make_pure_fn(&g_vm, "nan_cmp_fn", "return (x <= 1.0) || (x >= 1.0) || (x < 1.0) || (x > 1.0)"); fn != nil {
		append(&fn.inputs, engine.VG_Pin_Def{name = strings.clone("x"), pin_type = .Float, default_f32 = nan_v})
		append(&fn.outputs, engine.VG_Pin_Def{name = strings.clone("out"), pin_type = .Bool})
		res_nan, ok_rn := engine.vg_vm_eval_standalone_pure_node(&g_vm, &bb8, {}, 0.016, fn, 0, 0)
		testing.expect(t, ok_rn && !res_nan.val_bool, "NaN ordered comparisons (<, <=, >, >=) must all return false in VM")
	}

	if fn := _make_pure_fn(&g_vm, "u64_ops_fn", "return max(a, b)"); fn != nil {
		append(&fn.inputs, engine.VG_Pin_Def{name = strings.clone("a"), pin_type = .U64, default_u64 = 18_000_000_000_000_000_000})
		append(&fn.inputs, engine.VG_Pin_Def{name = strings.clone("b"), pin_type = .U64, default_u64 = 5})
		append(&fn.outputs, engine.VG_Pin_Def{name = strings.clone("out"), pin_type = .U64})
		res_u, ok_ru := engine.vg_vm_eval_standalone_pure_node(&g_vm, &bb8, {}, 0.016, fn, 0, 0)
		testing.expect(t, ok_ru && res_u.pin_type == .U64, "u64 max must preserve .U64 pin type")
		testing.expect_value(t, res_u.val_u64, u64(18_000_000_000_000_000_000))
	}

	if fn := _make_pure_fn(&g_vm, "u64_neg_eq_fn", "return (a == b) || (c == d)"); fn != nil {
		append(&fn.inputs, engine.VG_Pin_Def{name = strings.clone("a"), pin_type = .U64, default_u64 = max(u64)})
		append(&fn.inputs, engine.VG_Pin_Def{name = strings.clone("b"), pin_type = .Int64, default_i64 = -1})
		append(&fn.inputs, engine.VG_Pin_Def{name = strings.clone("c"), pin_type = .Int64, default_i64 = 1})
		append(&fn.inputs, engine.VG_Pin_Def{name = strings.clone("d"), pin_type = .F64, default_f64 = 1.5})
		append(&fn.outputs, engine.VG_Pin_Def{name = strings.clone("out"), pin_type = .Bool})
		res_eq, ok_re := engine.vg_vm_eval_standalone_pure_node(&g_vm, &bb8, {}, 0.016, fn, 0, 0)
		testing.expect(t, ok_re && !res_eq.val_bool, "max(u64) == -1 and i64(1) == f64(1.5) must both evaluate false")
	}
}

@(test)
test_v01_iter9_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Repo-wide invariant: every `.odin` file calling `undo.group_begin(` must have matching `undo.group_commit(`.
	_check_undo_groups :: proc(t: ^testing.T, dir: string, depth: int) {
		if depth > 12 || !os.is_dir(dir) do return
		h, err := os.open(dir)
		if err != nil do return
		defer os.close(h)
		entries, rerr := os.read_dir(h, -1, context.temp_allocator)
		if rerr != nil do return
		defer os.file_info_slice_delete(entries, context.temp_allocator)
		for e in entries {
			if strings.has_prefix(e.name, ".") do continue
			full, jerr := filepath.join({dir, e.name}, context.temp_allocator)
			if jerr != nil do continue
			if e.type == .Directory {
				if e.name == "packages" || e.name == "builds" || e.name == "external" || e.name == "undo" || e.name == "tests" do continue
				_check_undo_groups(t, full, depth + 1)
				continue
			}
			if e.type != .Regular || !strings.has_suffix(e.name, ".odin") do continue
			raw, ok := os.read_entire_file(full, context.temp_allocator)
			if ok != nil do continue
			txt := string(raw)
			begins := strings.count(txt, "undo.group_begin(")
			if begins > 0 {
				commits := strings.count(txt, "undo.group_commit(")
				testing.expectf(t, commits >= begins, "Uncommitted undo.group_begin in %s (begin=%d, commit=%d)", full, begins, commits)
			}
		}
	}
	for root in ([?]string{"haati", "core_components", "plugins"}) {
		_check_undo_groups(t, root, 0)
	}

	// B. Rich Text `\<` escape works standalone without needing any other markup tag
	plain_esc, _, has_m := text.parse_rich_text("HP \\< 10", context.temp_allocator)
	testing.expect(t, has_m, "escaped \\< must mark has_markup=true")
	testing.expect_value(t, plain_esc, "HP < 10")

	// C. Audio biquad reset preserves monotonic seqlock generation (no ABA collision on immediate republish)
	bq: audio.Audio_Atomic_Biquad
	audio.audio_biquad_publish_lowpass(&bq, true, 1200.0, 48000.0)
	st_before := bq.state
	audio.audio_biquad_reset(&bq)
	testing.expect(t, bq.state != 0 && (bq.state & 0x7FFF_FFFF) != (st_before & 0x7FFF_FFFF), "audio_biquad_reset must advance generation monotonically")

	// D. Motion clock eff_dt == 0 must not flip Ping_Pong direction or report Clamp end
	pp_dir: i8 = 1
	nt0, wrap0, _, end0 := motion.motion_advance_clip_clock(1.0, 0.0, 1.0, .Ping_Pong, &pp_dir)
	testing.expect(t, abs(nt0 - 1.0) < 1e-5 && !wrap0 && !end0 && pp_dir == 1, "eff_dt==0 must leave Ping_Pong state untouched")

	// E. Scientific notation in Math_Expr + VM string Store_Var_Scalar + Lifter variadic rollback & user #assert
	vars_sci := engine.vg_math_expr_extract_vars("x + 1e-5 * 2.5E+2", context.temp_allocator)
	testing.expect_value(t, len(vars_sci), 1)
	if len(vars_sci) == 1 {
		testing.expect_value(t, vars_sci[0], "x")
	}

	g_sci: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_sci)
	src_sci := `package iter9_vm_test
import hot "haati:engine/hot_api"
S9 :: struct {
	a:     f32,
	out_v: f32,
	msg:   string,
	nxt:   string,
}
@(event = "init")
on_init :: proc(st: ^S9) {
	#assert(size_of(S9) > 0)
	st.a = 1.0
	st.out_v = st.a + 1e-3
	st.nxt = "updated"
	st.msg = st.nxt
	hot.printf("v=%v %v", st.a, st.out_v)
}
`
	_, ok_s9 := engine.vg_lift_odin_source_to_graph(&g_sci, src_sci, "iter9_vm_test", context.temp_allocator)
	testing.expect(t, ok_s9, "iter9 script with scientific notation, user #assert, and variadic hot.printf must lift")
	has_assert_stmt := false
	has_variadic_fallback := false
	for n in g_sci.nodes {
		if strings.contains(n.odin_body, "#assert(size_of(S9) > 0)") do has_assert_stmt = true
		if strings.contains(n.odin_body, "hot.printf") do has_variadic_fallback = true
	}
	testing.expect(t, has_assert_stmt, "user #assert must be preserved (not stripped like MOTION_RIG_STATE_BYTES)")
	testing.expect(t, has_variadic_fallback, "variadic hot.printf with extra args must fall back losslessly to Odin_Stmt")

	bb9: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb9)
	engine.vg_eval_event_live(&g_sci, &bb9, {}, 0.016, .Event_Init)
	if oi := engine.vg_find_var_index(&g_sci, "out_v"); oi >= 0 {
		testing.expect(t, abs(bb9.slots[oi].val_f32 - 1.001) < 1e-4, "Math_Expr scientific notation 1e-3 must evaluate accurately in VM")
	}
	if mi := engine.vg_find_var_index(&g_sci, "msg"); mi >= 0 {
		testing.expect_value(t, string(bb9.slots[mi].val_cstr), "updated")
	}

	// F. Domain 4 project name validation (trailing dot, COM5, LPT9) & engine-sibling boundary
	_, _, ok_dot := engine.project_validate_new_name("BadName.")
	_, _, ok_com := engine.project_validate_new_name("COM5")
	_, _, ok_lpt := engine.project_validate_new_name("lpt9.proj")
	testing.expect(t, !ok_dot && !ok_com && !ok_lpt, "Windows trailing dot and COM5/LPT9 reserved names must be rejected")
}

@(test)
test_v01_iter10_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 4: `plugin_deps_generated.odin` must not retain stale `moonhug_animation` dependency.
	if dep_raw, derr := os.read_entire_file("haati/editor/inspector/plugin_deps_generated.odin", context.temp_allocator); derr == nil {
		testing.expect(t, !strings.contains(string(dep_raw), "moonhug_animation"), "plugin_deps_generated.odin must not reference moonhug_animation")
	}

	// B. Domain 3: Rich Text nested `<gradient>` -> `<color>` precedence + `!has_markup` zero-leak.
	plain_plain, runs_plain, has_plain := text.parse_rich_text("plain without tags")
	testing.expect(t, !has_plain && plain_plain == "plain without tags" && len(runs_plain) == 0, "plain rich text must report has_markup=false with zero allocations")

	plain_nest, runs_nest, has_nest := text.parse_rich_text("<gradient=#FF0000,#0000FF>A<color=#00FF00>B</color>C</gradient>", context.temp_allocator)
	testing.expect(t, has_nest && plain_nest == "ABC" && len(runs_nest) == 3, "nested gradient+color must produce 3 styled runs for ABC")
	if len(runs_nest) == 3 {
		testing.expect(t, runs_nest[1].has_color && abs(runs_nest[1].color.g - 1.0) < 1e-3 && runs_nest[1].color.r < 1e-3, "inner <color> must override outer <gradient>")
	}

	// C. Domain 2: Lifter & Transpiler (`bit_set`, secondary `*_State` struct, integer `/=`, non-state helper proc, bounded-array param).
	g_i10: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_i10)
	src_i10 := `package iter10_lift_test

My_Flag :: enum u8 {
	Grounded = 0,
	Dashing  = 1,
}

My_Flags :: bit_set[My_Flag; u8]

Main_State :: struct {
	counter: i32,
}

Helper_State :: struct {
	tag: i32,
}

@(bp_tunnel)
pure_pair :: proc(x: i32) -> (i32, i32) {
	return x + 1, x + 2
}

@(event = "init")
on_init :: proc(st: ^Main_State) {
	st.counter = 9
	st.counter /= 2
}
`
	diags10, ok10 := engine.vg_lift_odin_source_to_graph(&g_i10, src_i10, "iter10_lift_test", context.temp_allocator)
	testing.expectf(t, ok10 && len(diags10) == 0, "iter10 lifter script must lift cleanly (ok=%v diags=%d)", ok10, len(diags10))

	has_helper_struct := false
	for sd in g_i10.structs {
		if sd.name == "Helper_State" do has_helper_struct = true
	}
	testing.expect(t, has_helper_struct, "secondary *_State struct must be preserved in structs")

	has_bitset_alias := false
	for ed in g_i10.enums {
		if ed.name == "My_Flag" && ed.has_bitset && ed.bitset_name == "My_Flags" do has_bitset_alias = true
	}
	testing.expect(t, has_bitset_alias, "bit_set[My_Flag; u8] alias must be captured by lifter")

	no_state_ok := false
	for n in g_i10.nodes {
		if n.kind == .Custom_Proc_Entry && n.hot_proc_target == "pure_pair" {
			no_state_ok = n.lifted_no_state_param
		}
	}
	testing.expect(t, no_state_ok, "lifted helper proc without st: ^State must set lifted_no_state_param=true")

	// Integer `st.counter /= 2` must stay exact integer division (9 / 2 == 4, never 4.5 float Math_Expr).
	bb10: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb10)
	engine.vg_eval_event_live(&g_i10, &bb10, {}, 0.016, .Event_Init)
	if ci := engine.vg_find_var_index(&g_i10, "counter"); ci >= 0 {
		testing.expect_value(t, bb10.slots[ci].val_int, i32(4))
	}

	// Add a bounded-array parameter to `pure_pair` and verify transpiled Odin emits `My_Flags :: bit_set`,
	// `BP_Bounded_` typedef (never invalid `[<=8]`), and does NOT inject `st: ^Main_State` into `pure_pair`.
	for &n in g_i10.nodes {
		if n.kind == .Custom_Proc_Entry && n.hot_proc_target == "pure_pair" {
			_ = engine.vg_custom_proc_add_param_ex(&g_i10, n.uid, "buf", .Int, .Bounded_Array, "", false)
			break
		}
	}
	emitted_odin, _ := vs.transpile_graph_to_odin(&g_i10, context.temp_allocator)
	testing.expect(t, strings.contains(emitted_odin, "My_Flags :: bit_set[My_Flag"), "transpiler must emit bit_set alias")
	testing.expect(t, strings.contains(emitted_odin, "BP_Bounded_i32_8 :: struct"), "transpiler must emit BP_Bounded_* struct for bounded-array params")
	testing.expect(t, !strings.contains(emitted_odin, "[<=8]"), "transpiler must never emit invalid [<=8] Odin syntax")
	testing.expect(t, strings.contains(emitted_odin, "pure_pair :: proc(x: i32, buf: BP_Bounded_i32_8)"), "lifted no-state proc must not gain synthetic st: ^State param")

	// D. Domain 2 Evaluator: >64 B struct with Odin `string` field round-trips through Make_Struct -> Set_Variable -> Break_Struct.
	g_big: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_big)
	g_big.name = strings.clone("iter10_big_struct")
	g_big.next_uid = 1
	big_fields := make([dynamic]engine.VG_Struct_Field, 0, 7)
	for fi in 0 ..< 5 {
		append(&big_fields, engine.VG_Struct_Field{name = strings.clone(fi == 0 ? "v0" : (fi == 1 ? "v1" : (fi == 2 ? "v2" : (fi == 3 ? "v3" : "v4")))), pin_type = .Vec4})
	}
	append(&big_fields, engine.VG_Struct_Field{name = strings.clone("label"), pin_type = .String, is_odin_string = true})
	append(&big_fields, engine.VG_Struct_Field{name = strings.clone("tail_id"), pin_type = .Int})
	append(&g_big.structs, engine.VG_Struct_Decl{name = strings.clone("Big_Payload"), fields = big_fields})
	append(&g_big.variables, engine.VG_Var_Decl{name = strings.clone("box"), pin_type = .Struct_Val, custom_type_name = strings.clone("Big_Payload")})
	append(&g_big.variables, engine.VG_Var_Decl{name = strings.clone("out_label"), pin_type = .String})
	append(&g_big.variables, engine.VG_Var_Decl{name = strings.clone("out_tail"), pin_type = .Int})

	u_init := engine.vg_add_node(&g_big, .Event_Init, {})
	u_make := engine.vg_add_node(&g_big, .Make_Struct, {}, "Big_Payload")
	if mn := engine.vg_find_node(&g_big, u_make); mn != nil && len(mn.inputs) >= 7 {
		if mn.inputs[5].default_str != "" do delete(mn.inputs[5].default_str)
		mn.inputs[5].default_str = strings.clone("hello_large_struct")
		mn.inputs[6].default_int = 777
	}
	u_setb := engine.vg_add_node(&g_big, .Set_Variable, {}, "box")
	u_getb := engine.vg_add_node(&g_big, .Get_Variable, {}, "box")
	u_brk  := engine.vg_add_node(&g_big, .Break_Struct, {}, "Big_Payload")
	u_setl := engine.vg_add_node(&g_big, .Set_Variable, {}, "out_label")
	u_sett := engine.vg_add_node(&g_big, .Set_Variable, {}, "out_tail")
	append(&g_big.wires,
		engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_setb, to_pin = 0},
		engine.VG_Wire{from_uid = u_make, from_pin = 0, to_uid = u_setb, to_pin = 1},
		engine.VG_Wire{from_uid = u_setb, from_pin = 0, to_uid = u_setl, to_pin = 0},
		engine.VG_Wire{from_uid = u_getb, from_pin = 0, to_uid = u_brk,  to_pin = 0},
		engine.VG_Wire{from_uid = u_brk,  from_pin = 5, to_uid = u_setl, to_pin = 1},
		engine.VG_Wire{from_uid = u_setl, from_pin = 0, to_uid = u_sett, to_pin = 0},
		engine.VG_Wire{from_uid = u_brk,  from_pin = 6, to_uid = u_sett, to_pin = 1},
	)
	bb_big: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_big)
	engine.vg_eval_event_live(&g_big, &bb_big, {}, 0.016, .Event_Init)
	testing.expect_value(t, string(bb_big.slots[1].val_cstr), "hello_large_struct")
	testing.expect_value(t, bb_big.slots[2].val_int, i32(777))

	// E. Domain 2 Material Studio V2: imperative `vec3 col; if (...) { col = ...; } out_surf.albedo = col;` ordering
	// AND canonical `mat_v2_collect_mat_bindings` parity on colliding ident names!
	cat: mat_studio.GLSL_Node_Catalog
	defer mat_studio.glsl_catalog_destroy(&cat)
	mat_studio.glsl_catalog_refresh(&cat, "assets/shaders/lib", context.allocator)
	imp_glsl := `#version 450
layout(set = 2, binding = 0) uniform sampler2D tex;
#include "mat_lib/haati_surface.glsl"
layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;
void surface_eval(Surface_Input in_surf, inout Surface_Output out_surf) {
    vec3 col;
    if (in_surf.uv.x > 0.5) { col = vec3(1.0, 0.0, 0.0); } else { col = vec3(0.0, 1.0, 0.0); }
    out_surf.albedo = col;
}
`
	mg, mg_ok, _, mg_err := mat_studio.mat_v2_lift_glsl_to_graph(imp_glsl, &cat, "Iter10Order", context.allocator)
	testing.expectf(t, mg_ok, "imperative Custom_GLSL_Block shader must lift cleanly: %s", mg_err)
	if mg_ok {
		defer mat_studio.mat_graph_v2_destroy(&mg)
		emitted_glsl, eok, eerr := mat_studio.mat_v2_emit_glsl(&mg, &cat, context.temp_allocator)
		testing.expectf(t, eok, "imperative graph must emit GLSL cleanly: %s", eerr)
		i_decl := strings.index(emitted_glsl, "vec3 col;")
		i_if   := strings.index(emitted_glsl, "if (in_surf.uv.x > 0.5)")
		i_use  := strings.index(emitted_glsl, "expr_albedo = col;")
		testing.expectf(t, i_decl > 0 && i_if > i_decl && i_use > i_if, "emitted GLSL must preserve decl (%d) < if-write (%d) < read (%d)", i_decl, i_if, i_use)

		// Add colliding Constant("tint") before Uniform_Param("tint") and verify bindings match emitted GLSL (`tint_2`).
		_ = mat_studio.mat_graph_v2_add_const_node(&mg, .Vec3, {1, 0, 0, 0}, {}, "tint")
		_ = mat_studio.mat_graph_v2_add_uniform_node(&mg, "tint", .Vec3, {0, 1, 0, 1}, {})
		emitted2, eok2, _ := mat_studio.mat_v2_emit_glsl(&mg, &cat, context.temp_allocator)
		_, _, _, props2, bok2 := mat_studio.mat_v2_collect_mat_bindings(&mg, context.temp_allocator)
		testing.expect(t, eok2 && bok2 && len(props2) == 1, "colliding uniform binding collection must succeed")
		if len(props2) == 1 {
			testing.expect_value(t, props2[0].name, "tint_2")
			testing.expect(t, strings.contains(emitted2, "vec3 tint_2;"), "emitted MaterialUBO must match mat_v2_collect_mat_bindings ident 'tint_2'")
		}
	}
}

@(test)
test_v01_iter11_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer {
		test_ctx_end(tc)
		context.user_ptr = nil
	}

	// A. Domain 2 Lifter Pass 1a/1b: `State` declared BEFORE `enum` + `bit_set` must still lift
	//    the `bit_set` field as `.BitSet_U8`, and `transpile_graph_to_odin` must emit `transmute`
	//    (never invalid `u8(bitset)`), plus Exec/Data `Reroute_Knot` must transpile cleanly without `#panic`.
	src_i11 := `package iter11_lift_test

Iter11_State :: struct {
	flags:    Status_Flags,
	counter:  i32,
	out_val:  i32,
}

Status_Bit :: enum u8 {
	Ready  = 0,
	Active = 1,
}

Status_Flags :: bit_set[Status_Bit; u8]

@(event = "init")
on_init :: proc(st: ^Iter11_State) {
	st.counter = 5
}
`
	g11: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g11)
	d11, ok11 := engine.vg_lift_odin_source_to_graph(&g11, src_i11, "iter11_lift_test", context.temp_allocator)
	testing.expectf(t, ok11 && len(d11) == 0, "iter11 forward-declared bit_set script must lift cleanly (ok=%v diags=%d)", ok11, len(d11))
	if fi := engine.vg_find_var_index(&g11, "flags"); fi >= 0 {
		testing.expect_value(t, g11.variables[fi].pin_type, hot.Hot_Pin_Type.BitSet_U8)
		testing.expect_value(t, g11.variables[fi].custom_type_name, "Status_Flags")
	} else {
		testing.fail_now(t, "flags variable must be lifted")
	}

	// Splice an Exec Reroute_Knot into `on_init` and verify transpiler emits valid Odin (zero `#panic`).
	init_u := 0
	for n in g11.nodes {
		if n.kind == .Event_Init { init_u = n.uid; break }
	}
	if init_u != 0 {
		k_u := engine.vg_add_node(&g11, .Reroute_Knot, {}, "Exec")
		for &w in g11.wires {
			if w.from_uid == init_u && w.from_pin == 0 {
				orig_to := w.to_uid
				w.to_uid = k_u
				w.to_pin = 0
				append(&g11.wires, engine.VG_Wire{from_uid = k_u, from_pin = 0, to_uid = orig_to, to_pin = 0})
				break
			}
		}
	}
	emitted11, _ := vs.transpile_graph_to_odin(&g11, context.temp_allocator)
	testing.expect(t, !strings.contains(emitted11, "#panic"), "Exec Reroute_Knot must transpile transparently without #panic")
	testing.expect(t, strings.contains(emitted11, "st.counter = 5"), "Exec chain after Reroute_Knot must still emit")

	// B. Domain 2 Checkpoint Capture/Restore rebases `str_heap` AND `var_blobs` pointers cleanly!
	ent_h := engine.transform_new("iter11_cp_ent")
	g_cp: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_cp)
	g_cp.name = strings.clone("iter11_cp")
	g_cp.next_uid = 1
	big_f := make([dynamic]engine.VG_Struct_Field, 0, 5)
	for i in 0 ..< 5 {
		append(&big_f, engine.VG_Struct_Field{name = strings.clone(i == 0 ? "a" : (i == 1 ? "b" : (i == 2 ? "c" : (i == 3 ? "d" : "e")))), pin_type = .Vec4})
	}
	append(&g_cp.structs, engine.VG_Struct_Decl{name = strings.clone("Large80"), fields = big_f})
	append(&g_cp.variables, engine.VG_Var_Decl{name = strings.clone("msg"), pin_type = .String, default_str = strings.clone("before_swap")})
	append(&g_cp.variables, engine.VG_Var_Decl{name = strings.clone("payload"), pin_type = .Struct_Val, custom_type_name = strings.clone("Large80")})
	bb_ent := engine.visual_script_get_or_init_live_bb(ent_h, &g_cp)
	testing.expect(t, bb_ent != nil, "entity live blackboard must initialize")
	if bb_ent != nil {
		cp := engine.visual_script_capture_entity_checkpoint(ent_h)
		defer engine.visual_script_free_entity_checkpoint(&cp)
		// Mutate string & var_blob after checkpoint
		u_init_c := engine.vg_add_node(&g_cp, .Event_Init, {})
		u_set_m  := engine.vg_add_node(&g_cp, .Set_Variable, {}, "msg")
		if sn := engine.vg_find_node(&g_cp, u_set_m); sn != nil && len(sn.inputs) > 1 {
			if sn.inputs[1].default_str != "" do delete(sn.inputs[1].default_str)
			sn.inputs[1].default_str = strings.clone("mutated_after_checkpoint_much_longer_string")
		}
		append(&g_cp.wires, engine.VG_Wire{from_uid = u_init_c, from_pin = 0, to_uid = u_set_m, to_pin = 0})
		engine.vg_eval_event_live(&g_cp, bb_ent, ent_h, 0.016, .Event_Init)
		testing.expect_value(t, hot.slot_read_string(&bb_ent.slots[0]), "mutated_after_checkpoint_much_longer_string")

		engine.visual_script_restore_entity_checkpoint(&cp)
		testing.expect_value(t, hot.slot_read_string(&bb_ent.slots[0]), "before_swap")
		if len(bb_ent.str_heap[0]) > 0 {
			testing.expect(t, bb_ent.slots[0].str_ptr == raw_data(bb_ent.str_heap[0][:]), "restored str_ptr must point into restored str_heap")
		}
	}

	// C. Domain 2 Material cross-allocator `surface_tag` destroy (no mismatched-allocator free).
	{
		m := engine.Material{
			surface_tag = "Surface.Steel",
		}
		cloned_m := engine.material_clone(m, context.allocator)
		// Replace properties dynamic array using a different allocator (temp_allocator) to simulate UI scratch edits
		delete(cloned_m.properties)
		cloned_m.properties = make([dynamic]engine.Material_Property, 0, 1, context.temp_allocator)
		append(&cloned_m.properties, engine.Material_Property{name = strings.clone("k", context.temp_allocator), value = {1, 0, 0, 0}})
		engine.material_destroy_with(&cloned_m, context.temp_allocator)
		testing.expect_value(t, cloned_m.surface_tag, "")
	}

	// D. Domain 2 Material Studio V2: sampler ident pre-seeding + interleaved `out_surf.*` ordering!
	{
		cat11: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat11)
		mat_studio.glsl_catalog_refresh(&cat11, "assets/shaders/lib", context.allocator)
		interleaved_glsl := `#version 450
layout(set = 2, binding = 0) uniform sampler2D tex;
#include "mat_lib/haati_surface.glsl"
layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;
void surface_eval(Surface_Input in_surf, inout Surface_Output out_surf) {
    out_surf.albedo = vec3(1.0, 0.0, 0.0);
    if (in_surf.uv.x > 0.5) { out_surf.albedo = vec3(0.0, 1.0, 0.0); }
    out_surf.albedo = vec3(0.0, 0.0, 1.0);
    out_surf.roughness = 0.25;
}
`
		mg11, mok11, _, merr11 := mat_studio.mat_v2_lift_glsl_to_graph(interleaved_glsl, &cat11, "Iter11Interleaved", context.allocator)
		testing.expectf(t, mok11, "interleaved out_surf shader must lift cleanly: %s", merr11)
		if mok11 {
			defer mat_studio.mat_graph_v2_destroy(&mg11)
			emit11, eok11, _ := mat_studio.mat_v2_emit_glsl(&mg11, &cat11, context.temp_allocator)
			testing.expect(t, eok11, "interleaved graph must emit GLSL cleanly")
			i_red   := strings.index(emit11, "vec3(1.0, 0.0, 0.0)")
			i_if    := strings.index(emit11, "if (in_surf.uv.x > 0.5)")
			i_blue  := strings.index(emit11, "vec3(0.0, 0.0, 1.0)")
			i_rough := strings.index(emit11, "out_surf.roughness = 0.25;")
			testing.expectf(t, i_red > 0 && i_if > i_red && i_blue > i_if && i_rough > i_blue, "interleaved out_surf statements must preserve exact order (%d < %d < %d < %d)", i_red, i_if, i_blue, i_rough)
		}

		// Sampler ident pre-seeding: Uniform_Param("albedo_tex") added BEFORE Sampler_Decl("albedo_tex") must NOT steal sampler's ident!
		g_col: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&g_col)
		mat_studio.mat_graph_v2_make_default(&g_col, &cat11, "Iter11Collide", context.allocator)
		_ = mat_studio.mat_graph_v2_add_uniform_node(&g_col, "extra_map", .Float, {1, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_sampler_node(&g_col, "extra_map", 1, {}, {})
		slots11, idents11, _, ok_id11, _ := mat_studio.mat_v2_build_node_idents(&g_col, context.temp_allocator)
		testing.expect(t, ok_id11 && len(slots11) >= 2, "mat_v2_build_node_idents must succeed")
		sampler_ident := ""
		uniform_ident := ""
		for &gn in g_col.nodes {
			if gn.kind == .Sampler_Decl && gn.var_name == "extra_map" do sampler_ident = idents11[gn.id]
			if gn.kind == .Uniform_Param && gn.var_name == "extra_map" do uniform_ident = idents11[gn.id]
		}
		testing.expect_value(t, sampler_ident, "extra_map")
		testing.expect(t, uniform_ident != "" && uniform_ident != "extra_map", "earlier uniform must yield colliding ident to sampler")
	}

	// E. Domain 1 ControlRig `control_frame_apply_to_rig` recomputes spine & chest positions along solved pelvis/spine FK offsets!
	{
		rig: crig.ControlRig
		crig.reset_ControlRig(&rig)
		rig.bones.pelvis_rest = {pos = {0.0, 0.95, 0.0}, valid = true}
		rig.bones.spine_rest  = {pos = {0.0, 1.15, 0.0}, valid = true}
		rig.bones.chest_rest  = {pos = {0.0, 1.38, 0.0}, valid = true}
		cf := motion.control_frame_default()
		cf.pelvis_pos = {0.0, 1.0, 0.0}
		// 90 deg pitch forward around +X should move spine/chest forward in +Z instead of keeping stale rest vertical positions
		cf.pelvis_rot = {0.70710678, 0.0, 0.0, 0.70710678}
		crig.control_frame_apply_to_rig(&rig, cf)
		testing.expect(t, abs(rig.spine.position.z) > 0.05 && abs(rig.chest.position.z) > abs(rig.spine.position.z), "control_frame_apply_to_rig must recompute spine & chest positions from rotated pelvis/spine")
	}
}

// 13. Iteration 12 regression coverage: MotionPlayer/IK arbitration, Velocity_Pose
//     semi-implicit stability + spine pose update, Blueprint transpiler fixed-point
//     implicit params (recursive cycles + standalone EventGraph), hot API emissions,
//     vg_clone_node/vg_clone_graph metadata preservation, >64B Struct_Val ref_ptr,
//     BP_Bounded/State/bit_set backing lifter, Mat Studio V2 post_surface & "tex"
//     collision + WAR order, scene_save_subtrees_to_file append ID remapping, and
//     Relaunch SHM `scene_dirty` preservation.
@(test)
test_v01_iter12_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer {
		test_ctx_end(tc)
		context.user_ptr = nil
	}

	// A. Domain 1: MotionPlayer active driving guard, Velocity_Pose stability, Procedural_Pose spine.
	{
		e := engine.transform_new("iter12_mp_actor")
		_, mp_raw := engine.transform_add_comp(e, .MotionPlayer)
		mp := (^motion.MotionPlayer)(mp_raw)
		testing.expect(t, mp != nil, "MotionPlayer component must attach")
		if mp != nil {
			mp.enabled = true
			mp.has_posed = true
			testing.expect(t, motion.motion_player_is_actively_driving(e), "enabled+posed MotionPlayer must report actively driving")
			mp.enabled = false
			testing.expect(t, !motion.motion_player_is_actively_driving(e), "disabled MotionPlayer must NOT report actively driving")
		}

		dyn: crig.ControlRig_Dynamics
		pose := crig.default_rest_pose()
		pose.pelvis_pos = {0.0, 0.90, 0.0}
		pose.chest_pos  = {0.0, 1.50, 0.20}
		out := crig.dynamics_update(&dyn, pose, 0.05, 0.0, 500.0, 100.0, {1.0, 0.0, 0.0}, 0.5, 1.0)
		// Run several high-damping steps + inject NaN target to verify unconditional finiteness.
		for _ in 0 ..< 10 {
			out = crig.dynamics_update(&dyn, pose, 0.05, 0.0, 500.0, 100.0, {2.0, 0.0, 0.0}, 1.2, 1.0)
		}
		testing.expect(t, !math.is_nan(out.pelvis_pos.y) && !math.is_inf(out.pelvis_pos.y, 0) && abs(out.pelvis_pos.y) < 10.0, "semi-implicit dynamics must stay bounded under extreme damping")
		nan_pose := pose
		nan_pose.pelvis_pos.x = math.nan_f32()
		out_nan := crig.dynamics_update(&dyn, nan_pose, 0.05, 0.0, 120.0, 20.0, {math.nan_f32(), 0, 0}, math.nan_f32(), math.nan_f32())
		testing.expect(t, !math.is_nan(out_nan.pelvis_pos.x) && !math.is_nan(out_nan.chest_rot[3]), "NaN inputs to dynamics_update must not poison pose")

		rig: crig.ControlRig
		crig.reset_ControlRig(&rig)
		crig.control_rig_update_from_pose(&rig, pose)
		exp_spine := math.lerp(pose.pelvis_pos, pose.chest_pos, f32(0.45))
		testing.expect(t, abs(rig.spine.position.y - exp_spine.y) < 1e-4 && abs(rig.spine.position.z - exp_spine.z) < 1e-4, "control_rig_update_from_pose must interpolate spine.position")
	}

	// B. Domain 2: Lifter (State priority, BP_Bounded, bit_set backing type) + clone preservation.
	{
		src12 := `package iter12_lift

Door_State :: struct {
	open: bool,
}

State :: struct {
	samples: BP_Bounded_f32_3,
	mask:    Mask_Flags,
	counter: i32,
}

Mask_Bit :: enum u16 {
	A = 0,
	B = 1,
}

Mask_Flags :: bit_set[Mask_Bit; u16]

BP_Bounded_f32_3 :: struct {
	data:  [3]f32,
	count: i32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	st.counter = 1
}
`
		g12: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g12)
		d12, ok12 := engine.vg_lift_odin_source_to_graph(&g12, src12, "iter12_lift", context.temp_allocator)
		testing.expectf(t, ok12 && len(d12) == 0, "iter12 lifter source must lift cleanly (ok=%v diags=%d)", ok12, len(d12))
		testing.expect_value(t, g12.primary_state_name, "State")
		if si := engine.vg_find_var_index(&g12, "samples"); si >= 0 {
			testing.expect_value(t, g12.variables[si].container_kind, engine.VG_Container_Kind.Bounded_Array)
			testing.expect_value(t, g12.variables[si].array_count, 3)
		} else {
			testing.fail_now(t, "samples bounded array var must be lifted")
		}
		found_u16 := false
		for ed in g12.enums {
			if ed.name == "Mask_Bit" && ed.bitset_backing_type == "u16" do found_u16 = true
		}
		testing.expect(t, found_u16, "Mask_Bit must preserve bitset_backing_type == u16")
		emit12, _ := vs.transpile_graph_to_odin(&g12, context.temp_allocator)
		testing.expect(t, strings.contains(emit12, "bit_set[Mask_Bit; u16]"), "transpiler must emit exact bit_set backing type u16")

		// Clone preservation: lifted_delay_proc on node, lifted_hash on bit_field, bitset_backing_type on enum.
		n_orig := engine.VG_Node{uid = 7, kind = .Delay_Timer, lifted_delay_proc = strings.clone("after_wait")}
		defer engine.vg_destroy_node(&n_orig)
		n_copy := engine.vg_clone_node(&n_orig)
		defer engine.vg_destroy_node(&n_copy)
		testing.expect_value(t, n_copy.lifted_delay_proc, "after_wait")

		append(&g12.bit_fields, engine.VG_Bit_Field_Decl{name = strings.clone("Flags"), backing_type = strings.clone("u8"), lifted_hash = 0xCAFEBABE})
		g12_copy := engine.vg_clone_graph(&g12)
		defer engine.vg_destroy_graph(&g12_copy)
		testing.expect(t, len(g12_copy.bit_fields) == 1 && g12_copy.bit_fields[0].lifted_hash == 0xCAFEBABE, "vg_clone_graph must preserve bit_field lifted_hash")
		cloned_u16 := false
		for ed in g12_copy.enums {
			if ed.name == "Mask_Bit" && ed.bitset_backing_type == "u16" do cloned_u16 = true
		}
		testing.expect(t, cloned_u16, "vg_clone_graph must preserve enum bitset_backing_type")
	}

	// C. Domain 2: Transpiler recursive Call_Blueprint_Proc cycle safety, standalone EventGraph Custom_Proc_Entry `st`,
	//    Get_Transform_Pos pin 1 (`hot.pos_ref(self)`), EQS owner, Set_Time_Scale global/per-object, enum `#partial switch`.
	{
		gt: engine.Visual_Graph
		defer engine.vg_destroy_graph(&gt)
		gt.name = strings.clone("iter12_transpile")
		gt.next_uid = 1
		append(&gt.variables, engine.VG_Var_Decl{name = strings.clone("score"), pin_type = .Int})
		evars := make([dynamic]string, 0, 2)
		append(&evars, strings.clone("Idle"))
		append(&evars, strings.clone("Run"))
		append(&gt.enums, engine.VG_Enum_Decl{name = strings.clone("Mode"), variants = evars})
		append(&gt.variables, engine.VG_Var_Decl{name = strings.clone("mode"), pin_type = .Enum_U8, custom_type_name = strings.clone("Mode")})

		// Recursive pure Call_Blueprint_Proc `rec_fn` calling itself
		u_rec := engine.vg_add_node(&gt, .Custom_Proc_Entry, {}, "rec_fn")
		if rn := engine.vg_find_node(&gt, u_rec); rn != nil {
			rn.is_pure = true
			if rn.owner_proc != "" do delete(rn.owner_proc)
			rn.owner_proc = strings.clone("rec_fn")
		}
		u_call_rec := engine.vg_add_node(&gt, .Call_Blueprint_Proc, {}, "rec_fn")
		if cn := engine.vg_find_node(&gt, u_call_rec); cn != nil {
			if cn.owner_proc != "" do delete(cn.owner_proc)
			cn.owner_proc = strings.clone("rec_fn")
		}
		u_ret := engine.vg_add_node(&gt, .Proc_Return, {})
		if rtn := engine.vg_find_node(&gt, u_ret); rtn != nil {
			if rtn.owner_proc != "" do delete(rtn.owner_proc)
			rtn.owner_proc = strings.clone("rec_fn")
		}
		append(&gt.wires, engine.VG_Wire{from_uid = u_rec, from_pin = 1, to_uid = u_call_rec, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_call_rec, from_pin = 0, to_uid = u_ret, to_pin = 0})

		// Standalone EventGraph Custom_Proc_Entry (owner_proc == "") writing `st.score`
		u_ev := engine.vg_add_node(&gt, .Custom_Proc_Entry, {}, "on_hit_custom")
		u_set := engine.vg_add_node(&gt, .Set_Variable, {}, "score")
		u_pos := engine.vg_add_node(&gt, .Get_Transform_Pos, {})
		u_eqs := engine.vg_add_node(&gt, .EQS_Run_Query, {})
		u_ts_g := engine.vg_add_node(&gt, .Set_Time_Scale, {})
		if tn := engine.vg_find_node(&gt, u_ts_g); tn != nil do tn.per_object_ts = false
		u_ts_o := engine.vg_add_node(&gt, .Set_Time_Scale, {})
		if tn := engine.vg_find_node(&gt, u_ts_o); tn != nil do tn.per_object_ts = true
		u_sw := engine.vg_add_node(&gt, .Switch_Value, {}, "Mode")
		u_get_mode := engine.vg_add_node(&gt, .Get_Variable, {}, "mode")
		u_print := engine.vg_add_node(&gt, .Print_String, {})
		// Wire on_hit_custom(pin 1 Exec) -> Set_Variable -> EQS -> TS_global -> TS_obj -> Print(pos_ref) -> Switch(mode)
		append(&gt.wires, engine.VG_Wire{from_uid = u_ev, from_pin = 1, to_uid = u_set, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_set, from_pin = 0, to_uid = u_eqs, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_eqs, from_pin = 0, to_uid = u_ts_g, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_ts_g, from_pin = 0, to_uid = u_ts_o, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_ts_o, from_pin = 0, to_uid = u_print, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_pos, from_pin = 1, to_uid = u_print, to_pin = 1})
		append(&gt.wires, engine.VG_Wire{from_uid = u_print, from_pin = 0, to_uid = u_sw, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_get_mode, from_pin = 0, to_uid = u_sw, to_pin = 1})

		out_odin, _ := vs.transpile_graph_to_odin(&gt, context.temp_allocator)
		testing.expect(t, strings.contains(out_odin, "on_hit_custom :: proc(st: ^State, self: hot.Hot_Entity"), "standalone EventGraph Custom_Proc_Entry must receive st & self")
		testing.expect(t, strings.contains(out_odin, "hot.pos_ref(self)"), "Get_Transform_Pos pin 1 must emit hot.pos_ref(self)")
		testing.expect(t, strings.contains(out_odin, "owner = self"), "EQS_Run_Query must set owner = self")
		testing.expect(t, strings.contains(out_odin, "hot.set_time_scale(") && strings.contains(out_odin, "hot.set_object_timescale(self,"), "Set_Time_Scale must respect per_object_ts")
		testing.expect(t, strings.contains(out_odin, "#partial switch"), "enum Switch_Value must emit #partial switch")
	}

	// D. Domain 2: >64B Struct_Val ref_ptr points directly into var_blobs (zero 64B overflow).
	{
		e_big := engine.transform_new("iter12_big_struct_ent")
		g_big: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_big)
		g_big.name = strings.clone("iter12_big")
		g_big.next_uid = 1
		bfields := make([dynamic]engine.VG_Struct_Field, 0, 5)
		fnames := [5]string{"a", "b", "c", "d", "e"}
		for fn in fnames do append(&bfields, engine.VG_Struct_Field{name = strings.clone(fn), pin_type = .Vec4})
		append(&g_big.structs, engine.VG_Struct_Decl{name = strings.clone("Huge80"), fields = bfields})
		append(&g_big.variables, engine.VG_Var_Decl{name = strings.clone("huge"), pin_type = .Struct_Val, custom_type_name = strings.clone("Huge80")})
		bb := engine.visual_script_get_or_init_live_bb(e_big, &g_big)
		blob, has_blob := bb.var_blobs["huge"]
		testing.expect(t, bb != nil && has_blob && len(blob) == 80 + engine.VG_BLOB_TAIL_BYTES && bb.slots[0].byte_size == 80, "80-byte struct var_blob must initialize with 16B canary tail")
		if bb != nil && has_blob && len(blob) >= 80 {
			raw_p := engine.visual_script_get_entity_var_ptr_raw(e_big, "huge", .Struct_Val)
			testing.expect(t, raw_p == rawptr(&blob[0]), "raw var ptr for >64B Struct_Val must alias var_blobs directly")
			testing.expect(t, bb.slots[0].ref_ptr == rawptr(&blob[0]), "bb slot ref_ptr must alias var_blobs directly")
		}
	}

	// E. Domain 2: Material Studio V2 `post_surface` clone + `"tex"` ident reservation + WAR ordering.
	{
		cat12: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat12)
		mat_studio.glsl_catalog_refresh(&cat12, "assets/shaders/lib", context.allocator)
		g_m: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&g_m)
		mat_studio.mat_graph_v2_make_default(&g_m, &cat12, "Iter12Mat", context.allocator)
		cid := mat_studio.mat_graph_v2_add_custom_block(&g_m, "Post", "out_surf.albedo *= 0.5;", "", {})
		if cn := mat_studio.mat_graph_v2_find_node(&g_m, cid); cn != nil do cn.post_surface = true
		g_m_copy := mat_studio.mat_graph_v2_clone(&g_m, context.allocator)
		defer mat_studio.mat_graph_v2_destroy(&g_m_copy)
		cn_copy := mat_studio.mat_graph_v2_find_node(&g_m_copy, cid)
		testing.expect(t, cn_copy != nil && cn_copy.post_surface, "mat_graph_v2_clone must preserve node post_surface flag")

		// Remove default sampler so 0 samplers exist, add a Uniform_Param named "tex", verify it yields "tex".
		for i := len(g_m.nodes) - 1; i >= 0; i -= 1 {
			if g_m.nodes[i].kind == .Sampler_Decl {
				mat_studio.mat_graph_v2_remove_node(&g_m, g_m.nodes[i].id)
			}
		}
		u_tex_id := mat_studio.mat_graph_v2_add_uniform_node(&g_m, "tex", .Float, {1, 0, 0, 0}, {})
		_, idents12, _, ok_i12, _ := mat_studio.mat_v2_build_node_idents(&g_m, context.temp_allocator)
		testing.expect(t, ok_i12 && idents12[u_tex_id] != "tex", "uniform named 'tex' must yield when fallback sampler2D tex is emitted")
	}

	// F. Domain 3: `scene_save_subtrees_to_file` append remaps colliding Local_IDs + Relaunch SHM `scene_dirty`.
	{
		tmp_sc := "builds/_haati_iter12_append_test.scene"
		defer os.remove(tmp_sc)
		sc := engine.sm_scene_get_active()
		ent_a := engine.transform_new("Append_Target_A")
		testing.expect(t, sc != nil && ent_a != {}, "active test scene and entity must exist")
		if sc != nil && ent_a != {} {
			targets := [1]engine.Transform_Handle{ent_a}
			pos := [1][3]f32{{1, 2, 3}}
			rot := [1][4]f32{{0, 0, 0, 1}}
			scl := [1][3]f32{{1, 1, 1}}
			ok_w1 := engine.scene_save_subtrees_to_file(sc, targets[:], pos[:], rot[:], scl[:], "Root", tmp_sc, false)
			ok_w2 := engine.scene_save_subtrees_to_file(sc, targets[:], pos[:], rot[:], scl[:], "Root", tmp_sc, true)
			testing.expect(t, ok_w1 && ok_w2, "initial save and append of same entity must both succeed")
			if raw, rerr := os.read_entire_file(tmp_sc, context.temp_allocator); rerr == nil {
				sf: engine.SceneFile
				if engine.scene_binary_decode(raw, &sf) {
					defer engine.scene_file_destroy(&sf)
					seen := make(map[engine.Local_ID]bool, len(sf.transforms), context.temp_allocator)
					dup := false
					for tr in sf.transforms {
						if seen[tr.local_id] do dup = true
						seen[tr.local_id] = true
					}
					testing.expect(t, !dup && len(sf.transforms) == 3, "appended subtree must remap colliding Local_IDs cleanly (root + 2 unique children)")
				}
			}
		}

		// Relaunch SHM scene_dirty round-trip (clean stays false, dirty stays true)
		shm_clean := "haati_iter12_shm_clean"
		h_c, ok_c := engine.relaunch_shm_create(shm_clean, engine.Relaunch_SHM_Snapshot{has_scene_bytes = true, scene_dirty = false, scene_path = "a.scene", scene_bytes = []u8{1, 2, 3}})
		testing.expect(t, ok_c, "relaunch_shm_create (clean) must succeed")
		if ok_c {
			defer engine.relaunch_shm_close(h_c)
			snap_c, ok_rc := engine.relaunch_shm_read(shm_clean, context.temp_allocator)
			testing.expect(t, ok_rc && snap_c.has_scene_bytes && !snap_c.scene_dirty, "clean Relaunch SHM must round-trip scene_dirty == false")
		}
		shm_dirty := "haati_iter12_shm_dirty"
		h_d, ok_d := engine.relaunch_shm_create(shm_dirty, engine.Relaunch_SHM_Snapshot{has_scene_bytes = true, scene_dirty = true, scene_path = "b.scene", scene_bytes = []u8{4, 5, 6}})
		testing.expect(t, ok_d, "relaunch_shm_create (dirty) must succeed")
		if ok_d {
			defer engine.relaunch_shm_close(h_d)
			snap_d, ok_rd := engine.relaunch_shm_read(shm_dirty, context.temp_allocator)
			testing.expect(t, ok_rd && snap_d.has_scene_bytes && snap_d.scene_dirty, "dirty Relaunch SHM must round-trip scene_dirty == true")
		}
	}
}

// 14. Iteration 13 regression coverage: MotionPlayer stop releases IK lock, TRS decompose,
//     Hot_Slot <=64B/>64B struct ABI safety, VM string Load_Var_Copy UAF safety, transpiler
//     domain nodes + multi-return hoist scoping + Sequence blocks + Split input/output pins,
//     lifter non-State `^*_State` & `using` preservation, Mat Studio V2 Int/Bool/UInt UBO,
//     and odin_intel rename scoping (fields, enums, bit_fields, labels, shadowed locals).
@(test)
test_v01_iter13_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer {
		test_ctx_end(tc)
		context.user_ptr = nil
	}

	// A. Domain 1: `motion_player_stop` clears `has_posed` + `engine.trs_decompose` round-trip.
	{
		e := engine.transform_new("iter13_mp")
		_, mp_raw := engine.transform_add_comp(e, .MotionPlayer)
		mp := (^motion.MotionPlayer)(mp_raw)
		if mp != nil {
			mp.enabled = true
			mp.playing = true
			mp.has_posed = true
			testing.expect(t, motion.motion_player_is_actively_driving(e), "active MotionPlayer must drive")
			motion.motion_player_stop(mp)
			testing.expect(t, !mp.has_posed && !motion.motion_player_is_actively_driving(e), "motion_player_stop must release ControlRig/IK lock")
		}
		m := engine.trs_matrix({1.5, -2.25, 3.0}, {0, 0, 0, 1}, {2.0, 0.5, -1.5})
		p, _, s := engine.trs_decompose(m)
		testing.expect(t, abs(p.x - 1.5) < 1e-4 && abs(s.x - 2.0) < 1e-4 && abs(s.z + 1.5) < 1e-4, "trs_decompose must preserve position and signed scale")
	}

	// B. Domain 2: `Hot_Slot` struct ABI (`<= 64B` ref_ptr & val_byte_len; `> 64B` unwired OOB guard).
	{
		Small :: struct { a: i32, b: f32 }
		Big80 :: struct { v: [5][4]f32 }
		sv := Small{a = 42, b = 3.5}
		s_inl: hot.Hot_Slot
		hot.slot_write_struct(nil, &s_inl, &sv)
		testing.expect_value(t, s_inl.val_byte_len, u8(size_of(Small)))
		sv_out, ok_s := hot.slot_read_struct(&s_inl, Small)
		testing.expect(t, ok_s && sv_out.a == 42 && abs(sv_out.b - 3.5) < 1e-5, "<=64B inline struct round-trip must succeed")

		// Copy_Value slot with ref_ptr set (as transpiled Call_Hot_Proc emits) must read ref_ptr, NOT zero val_bytes!
		s_ref := hot.Hot_Slot{pin_type = .Struct_Val, pass_mode = .Copy_Value, ref_ptr = &sv, byte_size = u32(size_of(Small))}
		sv_ref, ok_sr := hot.slot_read_struct(&s_ref, Small)
		testing.expect(t, ok_sr && sv_ref.a == 42, "<=64B Copy_Value slot with ref_ptr must not read zero val_bytes")

		// Unwired/zero >64B slot must fail cleanly without reading past 64B val_bytes!
		s_zero: hot.Hot_Slot
		_, ok_big := hot.slot_read_struct(&s_zero, Big80)
		testing.expect(t, !ok_big, "unwired >64B struct slot must return ok=false cleanly")
	}

	// C. Domain 2: Transpiler domain nodes, multi-return hoist scoping, Sequence blocks, Split pins.
	{
		gt: engine.Visual_Graph
		defer engine.vg_destroy_graph(&gt)
		gt.name = strings.clone("iter13_transpile")
		gt.next_uid = 1
		append(&gt.variables, engine.VG_Var_Decl{name = strings.clone("out_f"), pin_type = .Float})
		append(&gt.variables, engine.VG_Var_Decl{name = strings.clone("tex_ref"), pin_type = .Asset, default_str = strings.clone("assets/a.png")})

		u_tick := engine.vg_add_node(&gt, .Event_Tick, {})
		u_aud  := engine.vg_add_node(&gt, .Audio_Play_Spatial_3D, {}, "Sfx_Hit")
		u_bus  := engine.vg_add_node(&gt, .Audio_Bus_Send, {}, "SFX")
		u_vfx  := engine.vg_add_node(&gt, .VFX_Emitter_Spawn, {}, "Sparks")
		u_ik   := engine.vg_add_node(&gt, .Anim_IK_Target, {}, "Hand_R")
		u_eqs  := engine.vg_add_node(&gt, .EQS_Run_Query, {})
		u_csg  := engine.vg_add_node(&gt, .CSG_Brush_Stamp, {})
		u_slc  := engine.vg_add_node(&gt, .CSG_Slice_Plane, {})
		u_gc   := engine.vg_add_node(&gt, .Get_Component, {}, "Light")
		u_bl   := engine.vg_add_node(&gt, .Anim_Blend_Layered, {})
		u_set  := engine.vg_add_node(&gt, .Set_Variable, {}, "out_f")
		u_seq  := engine.vg_add_node(&gt, .Sequence, {})
		u_p1   := engine.vg_add_node(&gt, .Print_String, {}, "arm1")
		u_p2   := engine.vg_add_node(&gt, .Print_String, {}, "arm2")
		// Split `Audio_Play_Spatial_3D` Pos input (pin 1) to verify split input assembly
		if an := engine.vg_find_node(&gt, u_aud); an != nil && len(an.inputs) > 1 {
			an.inputs[1].split_expanded = true
			append(&an.inputs, engine.VG_Pin_Def{name = strings.clone("Pos.x"), pin_type = .Float, default_f32 = 7.0, split_parent_name = strings.clone("Pos"), split_field_name = strings.clone("x")})
			append(&an.inputs, engine.VG_Pin_Def{name = strings.clone("Pos.y"), pin_type = .Float, default_f32 = 8.0, split_parent_name = strings.clone("Pos"), split_field_name = strings.clone("y")})
			append(&an.inputs, engine.VG_Pin_Def{name = strings.clone("Pos.z"), pin_type = .Float, default_f32 = 9.0, split_parent_name = strings.clone("Pos"), split_field_name = strings.clone("z")})
		}
		append(&gt.wires, engine.VG_Wire{from_uid = u_tick, from_pin = 0, to_uid = u_aud, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_aud,  from_pin = 0, to_uid = u_bus, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_bus,  from_pin = 0, to_uid = u_vfx, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_vfx,  from_pin = 0, to_uid = u_ik,  to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_ik,   from_pin = 0, to_uid = u_eqs, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_eqs,  from_pin = 0, to_uid = u_csg, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_csg,  from_pin = 0, to_uid = u_slc, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_slc,  from_pin = 0, to_uid = u_gc,  to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_gc,   from_pin = 0, to_uid = u_set, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_bl,   from_pin = 0, to_uid = u_set, to_pin = 1})
		append(&gt.wires, engine.VG_Wire{from_uid = u_set,  from_pin = 0, to_uid = u_seq, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_seq,  from_pin = 0, to_uid = u_p1,  to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_seq,  from_pin = 1, to_uid = u_p2,  to_pin = 0})

		em, _ := vs.transpile_graph_to_odin(&gt, context.temp_allocator)
		testing.expect(t, !strings.contains(em, "#panic") && !strings.contains(em, "val_"), "all built-in domain nodes must emit valid Odin without #panic or val_")
		testing.expect(t, strings.contains(em, `hot.audio_play_spatial_3d(self, "Sfx_Hit", [3]f32{f32(7), f32(8), f32(9)}`), "Audio_Play_Spatial_3D must pass action_name + split Vec3 input")
		testing.expect(t, strings.contains(em, `hot.audio_set_bus_send("SFX"`), "Audio_Bus_Send must pass action_name")
		testing.expect(t, strings.contains(em, `hot.vfx_emitter_spawn(self, "Sparks"`), "VFX_Emitter_Spawn must pass action_name")
		testing.expect(t, strings.contains(em, `hot.anim_set_ik_target(self, "Hand_R"`), "Anim_IK_Target must pass action_name")
		testing.expect(t, strings.contains(em, "target_pos = [3]f32{0, 0, 0}, radius = max(f32(16), f32(1.0)), step_size = eq_step_"), "EQS_Run_Query must map all 4 inputs cleanly")
		testing.expect(t, strings.contains(em, `hot.csg_stamp_brush([3]f32{0, 0, 0}, f32(1.6), f32(12), "")`), "CSG_Brush_Stamp must emit string cut_mat")
		testing.expect(t, strings.contains(em, `get_component_by_name(self, "Light"`), "Get_Component must emit get_component_by_name")
		testing.expect(t, strings.contains(em, `default:"assets/a.png"`), "Asset var default tag must be emitted")
	}

	// D. Domain 2: Lifter preserves non-State `^*_State` params and `using` parent metadata.
	{
		src13 := `package iter13_lift

Base_Data :: struct {
	hp: f32,
}

Derived_Data :: struct {
	using base: Base_Data,
	armor: f32,
}

Door_State :: struct {
	open: bool,
}

State :: struct {
	count: i32,
}

@(node)
toggle_door :: proc(st: ^State, door: ^Door_State) {
	st.count += 1
}
`
		g13: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g13)
		d13, ok13 := engine.vg_lift_odin_source_to_graph(&g13, src13, "iter13_lift", context.temp_allocator)
		testing.expectf(t, ok13 && len(d13) == 0, "iter13 lifter must succeed cleanly (ok=%v diags=%d)", ok13, len(d13))
		has_using := false
		for sd in g13.structs {
			if sd.name == "Derived_Data" && sd.using_parent_name == "Base_Data" do has_using = true
		}
		testing.expect(t, has_using, "using base: Base_Data must populate using_parent_name")
		has_door_pin := false
		for n in g13.nodes {
			if n.kind == .Odin_Function_Node && (n.title == "toggle_door" || n.hot_proc_target == "toggle_door") {
				for ip in n.inputs {
					if ip.name == "door" && ip.custom_type_name == "Door_State" do has_door_pin = true
				}
			}
		}
		testing.expect(t, has_door_pin, "non-State ^Door_State parameter must NOT be stripped")
	}

	// E. Domain 2: Material Studio V2 `.UInt` UBO round-trip & `.Int`/`.Bool` Custom_GLSL_Block rewrite.
	{
		cat13: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat13)
		mat_studio.glsl_catalog_refresh(&cat13, "assets/shaders/lib", context.allocator)
		g_m: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&g_m)
		mat_studio.mat_graph_v2_make_default(&g_m, &cat13, "Iter13UBO", context.allocator)
		_ = mat_studio.mat_graph_v2_add_uniform_node(&g_m, "mode", .Int, {1, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_uniform_node(&g_m, "flag", .Bool, {1, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_custom_block(&g_m, "Logic", "if (flag && mode == 1) { out_surf.roughness = 0.2; }", "", {})
		emit_m, ok_em, _ := mat_studio.mat_v2_emit_glsl(&g_m, &cat13, context.temp_allocator)
		testing.expect(t, ok_em && strings.contains(emit_m, "(haati_ubo.flag >= 0.5)") && strings.contains(emit_m, "int(round(haati_ubo.mode))"), "Bool/Int UBO uniforms in Custom_GLSL_Block must emit valid float coercions")
	}

	// F. Domain 3: `odin_intel` package rename skips fields/enums/bit_fields/labels/type-switch,
	//    enum/bit_field decl rename classifies as member rename, and shadowed local rename stays strictly inner!
	{
		src_ren := `package iter13_ren
state :: 1
Box :: struct { state: int }
Flags :: bit_field u32 { state: bool | 1 }
Mode :: enum { state, Run }
use_all :: proc(x: int, u: union{int, f32}) {
	state: for _ in 0..<1 {
		break state
	}
	switch state in u {
	case int: _ = state
	}
	if x > 0 {
		x := 2
		_ = x
	}
	_ = x
	_ = state
	m := Mode.state
	_ = m
}
`
		doc: intel.Document
		testing.expect(t, intel.document_init(&doc, "iter13_ren.odin", context.allocator), "doc init")
		defer intel.document_destroy(&doc, context.allocator)
		_ = intel.document_update(&doc, src_ren, 1)

		// 1. Package symbol `state`: only declaration (`state :: 1`) and `_ = state` = 2 sites!
		p_pkg, ok_pkg := intel.plan_workspace_rename(&doc, nil, nil, strings.index(src_ren, "state :: 1"), "g_state", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_pkg && p_pkg.total_edits == 2, "package symbol rename must touch only 2 sites (not struct/bf/enum/label/type-switch), got %d", p_pkg.total_edits)

		// 2. Enum variant `state` from its declaration in `Mode :: enum { state, Run }`: member rename, 2 sites (`state` + `Mode.state`)!
		enum_off := strings.index(src_ren, "Mode :: enum { state") + len("Mode :: enum { ")
		p_en, ok_en := intel.plan_workspace_rename(&doc, nil, nil, enum_off, "Idle", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_en && p_en.is_member_rename && p_en.total_edits == 2, "enum variant decl rename must classify as member rename (2 sites), got member=%v edits=%d", p_en.is_member_rename, p_en.total_edits)

		// 3. Inner shadowed local `x := 2`: only inner `x := 2` and `_ = x` = 2 sites (never outer param `x`)!
		inner_x := strings.index(src_ren, "x := 2")
		p_loc, ok_loc := intel.plan_workspace_rename(&doc, nil, nil, inner_x, "inner_v", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_loc && p_loc.is_local_scope && p_loc.total_edits == 2, "inner shadowed local rename must touch only 2 inner sites, got %d", p_loc.total_edits)
	}
}

@(test)
test_v01_iter14_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 2: `hot.slot_read_string_temp` avoids stack UAR + VM `<64B` string copy/mutation safety + bit-field packing.
	{
		s_inl := hot.Hot_Slot{pin_type = .String}
		hot.slot_write_string(&s_inl, "hello_short")
		sv := hot.slot_read_string_temp(nil, &s_inl)
		testing.expect_value(t, sv, "hello_short")
		if len(sv) > 0 {
			sv_addr := uintptr(raw_data(sv))
			slot_lo := uintptr(&s_inl)
			slot_hi := slot_lo + size_of(hot.Hot_Slot)
			testing.expect(t, sv_addr < slot_lo || sv_addr >= slot_hi, "slot_read_string_temp must clone <64B inline string off Hot_Slot stack frame")
		}

		// VM string copy + subsequent mutation on <64B string must not yield empty string or alias
		src_str := `package iter14_vm_str

State :: struct {
	a: string,
	b: string,
}

@(event = "init")
on_init :: proc(st: ^State) {
	st.a = "short_a"
	st.b = st.a
	st.a = "mutated_a"
}
`
		g_s: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_s)
		ds, oks := engine.vg_lift_odin_source_to_graph(&g_s, src_str, "iter14_vm_str", context.temp_allocator)
		testing.expectf(t, oks && len(ds) == 0, "vm str script must lift cleanly (ok=%v diags=%d)", oks, len(ds))
		bb_s: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb_s)
		engine.vg_eval_event_live(&g_s, &bb_s, {}, 1.0 / 60.0, .Event_Init)
		va, vb := "", ""
		for v, vi in g_s.variables {
			if v.name == "a" do va = hot.slot_read_string(&bb_s.slots[vi])
			if v.name == "b" do vb = hot.slot_read_string(&bb_s.slots[vi])
		}
		testing.expectf(t, va == "mutated_a" && vb == "short_a", "VM <64B string copy must decouple cleanly (a=%q b=%q)", va, vb)

		// Evaluator Make_Struct + Break_Struct bit-field packing/unpacking (unsigned + signed sign-extension)
		g_bf: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_bf)
		g_bf.name = strings.clone("iter14_bf")
		g_bf.next_uid = 1
		bf_d := engine.VG_Bit_Field_Decl{
			name         = strings.clone("PackedBits"),
			backing_type = strings.clone("u32"),
		}
		append(&bf_d.fields, engine.VG_Bit_Field_Member{name = strings.clone("a"), type_name = strings.clone("u8"), bit_width = 5})
		append(&bf_d.fields, engine.VG_Bit_Field_Member{name = strings.clone("b"), type_name = strings.clone("i8"), bit_width = 4})
		append(&bf_d.fields, engine.VG_Bit_Field_Member{name = strings.clone("c"), type_name = strings.clone("bool"), bit_width = 1})
		append(&g_bf.bit_fields, bf_d)
		append(&g_bf.variables, engine.VG_Var_Decl{name = strings.clone("out_a"), pin_type = .U8})
		append(&g_bf.variables, engine.VG_Var_Decl{name = strings.clone("out_b"), pin_type = .I8})
		append(&g_bf.variables, engine.VG_Var_Decl{name = strings.clone("out_c"), pin_type = .Bool})

		u_ev := engine.vg_add_node(&g_bf, .Event_Init, {})
		u_mk := engine.vg_add_node(&g_bf, .Make_Struct, {}, "PackedBits")
		u_br := engine.vg_add_node(&g_bf, .Break_Struct, {}, "PackedBits")
		if mn := engine.vg_find_node(&g_bf, u_mk); mn != nil && len(mn.inputs) >= 3 {
			mn.inputs[0].default_u64 = 21
			mn.inputs[1].default_int = -5
			mn.inputs[2].default_bool = true
		}
		u_sa := engine.vg_add_node(&g_bf, .Set_Variable, {}, "out_a")
		u_sb := engine.vg_add_node(&g_bf, .Set_Variable, {}, "out_b")
		u_sc := engine.vg_add_node(&g_bf, .Set_Variable, {}, "out_c")
		append(&g_bf.wires, engine.VG_Wire{from_uid = u_ev, from_pin = 0, to_uid = u_sa, to_pin = 0})
		append(&g_bf.wires, engine.VG_Wire{from_uid = u_sa, from_pin = 0, to_uid = u_sb, to_pin = 0})
		append(&g_bf.wires, engine.VG_Wire{from_uid = u_sb, from_pin = 0, to_uid = u_sc, to_pin = 0})
		append(&g_bf.wires, engine.VG_Wire{from_uid = u_mk, from_pin = 0, to_uid = u_br, to_pin = 0})
		append(&g_bf.wires, engine.VG_Wire{from_uid = u_br, from_pin = 0, to_uid = u_sa, to_pin = 1})
		append(&g_bf.wires, engine.VG_Wire{from_uid = u_br, from_pin = 1, to_uid = u_sb, to_pin = 1})
		append(&g_bf.wires, engine.VG_Wire{from_uid = u_br, from_pin = 2, to_uid = u_sc, to_pin = 1})

		bb_bf: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb_bf)
		engine.vg_eval_event_live(&g_bf, &bb_bf, {}, 1.0 / 60.0, .Event_Init)
		testing.expectf(t, bb_bf.slots[0].val_u8 == 21 && bb_bf.slots[1].val_i8 == -5 && bb_bf.slots[2].val_bool,
			"Make_Struct/Break_Struct bit-field round-trip failed (a=%d b=%d c=%v)", bb_bf.slots[0].val_u8, bb_bf.slots[1].val_i8, bb_bf.slots[2].val_bool)
	}

	// B. Domain 2: Lifter `using` non-duplication + fixed-array param capacity + Transpiler coercions.
	{
		src14 := `package iter14_lift
Base :: struct { hp: f32 }
Child :: struct {
	using base: Base,
	armor: f32,
}
State :: struct {
	label: cstring,
	buf:   [16]f32,
}
@(node)
sum_arr :: proc(st: ^State, vals: [16]f32) -> f32 {
	return vals[0]
}
`
		g14: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g14)
		d14, ok14 := engine.vg_lift_odin_source_to_graph(&g14, src14, "iter14_lift", context.temp_allocator)
		testing.expectf(t, ok14 && len(d14) == 0, "iter14 lift must succeed (ok=%v diags=%d)", ok14, len(d14))
		child_field_count := -1
		for sd in g14.structs {
			if sd.name == "Child" {
				testing.expect_value(t, sd.using_parent_name, "Base")
				child_field_count = len(sd.fields)
			}
		}
		testing.expect_value(t, child_field_count, 1)

		found_fixed16 := false
		for n in g14.nodes {
			if (n.kind == .Odin_Function_Node || n.kind == .Custom_Proc_Entry) && (n.title == "sum_arr" || n.hot_proc_target == "sum_arr" || n.var_name == "sum_arr") {
				for p in n.inputs {
					if p.name == "vals" && p.container_kind == .Fixed_Array && p.custom_type_name == "[16]f32" {
						found_fixed16 = true
					}
				}
				for p in n.outputs {
					if p.name == "vals" && p.container_kind == .Fixed_Array && p.custom_type_name == "[16]f32" {
						found_fixed16 = true
					}
				}
			}
		}
		testing.expect(t, found_fixed16, "fixed-array proc param [16]f32 must preserve exact capacity on lifted pin")

		// Transpiler checks: For_Loop i32(i_N), cstring->string coercion, fixed-array -> slice coercion, Hot_Slot temp string
		gt: engine.Visual_Graph
		defer engine.vg_destroy_graph(&gt)
		gt.name = strings.clone("iter14_tr")
		gt.next_uid = 1
		append(&gt.variables, engine.VG_Var_Decl{name = strings.clone("lbl"), pin_type = .String})
		append(&gt.variables, engine.VG_Var_Decl{name = strings.clone("out_i"), pin_type = .Int})
		u_tk := engine.vg_add_node(&gt, .Event_Tick, {})
		u_fl := engine.vg_add_node(&gt, .For_Loop, {})
		u_si := engine.vg_add_node(&gt, .Set_Variable, {}, "out_i")
		u_gv := engine.vg_add_node(&gt, .Get_Variable, {}, "lbl")
		u_pr := engine.vg_add_node(&gt, .Print_String, {})
		append(&gt.wires, engine.VG_Wire{from_uid = u_tk, from_pin = 0, to_uid = u_fl, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_fl, from_pin = 0, to_uid = u_si, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_fl, from_pin = 1, to_uid = u_si, to_pin = 1})
		append(&gt.wires, engine.VG_Wire{from_uid = u_si, from_pin = 0, to_uid = u_pr, to_pin = 0})
		append(&gt.wires, engine.VG_Wire{from_uid = u_gv, from_pin = 0, to_uid = u_pr, to_pin = 1})
		em, _ := vs.transpile_graph_to_odin(&gt, context.temp_allocator)
		testing.expect(t, strings.contains(em, "i32(i_"), "For_Loop Index pin must cast loop var to i32")
		testing.expect(t, strings.contains(em, "string(st.lbl)"), "cstring var wired to Print_String must coerce to string(st.lbl)")
	}

	// C. Domain 2: Material Studio V2 mutation ident stability + @type UBO round-trip + shadowing-safe UBO rewrite.
	{
		cat14: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat14)
		mat_studio.glsl_catalog_refresh(&cat14, "assets/shaders/lib", context.allocator)

		g_m: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&g_m)
		mat_studio.mat_graph_v2_make_default(&g_m, &cat14, "Iter14Mat", context.allocator)
		_ = mat_studio.mat_graph_v2_add_uniform_node(&g_m, "steps", .Int, {4, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_uniform_node(&g_m, "enable_fx", .Bool, {1, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_uniform_node(&g_m, "mask_bits", .UInt, {3, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_custom_block(&g_m, "ShadowBlock",
			"int steps = steps + 1;\nif (enable_fx) { out_surf.roughness = float(steps) * 0.1 + float(mask_bits) * 0.01; }", "", {})

		emit14, ok_e14, _ := mat_studio.mat_v2_emit_glsl(&g_m, &cat14, context.temp_allocator)
		testing.expect(t, ok_e14, "mat_v2_emit_glsl must succeed")
		testing.expect(t, strings.contains(emit14, "@type(int)") && strings.contains(emit14, "@type(bool)") && strings.contains(emit14, "@type(uint)"),
			"float-packed int/bool/uint uniforms must emit @type(...) annotations")
		testing.expect(t, strings.contains(emit14, "int steps = int(round(haati_ubo.steps)) + 1;"),
			"shadowing decl `int steps = steps + 1;` must rewrite RHS UBO read to haati_ubo.steps while keeping LHS decl")
		testing.expect(t, strings.contains(emit14, "float(steps)"),
			"subsequent use of shadowed local `steps` must NOT be rewritten to int(round(steps))")

		lifted14, ok_l14, _, _ := mat_studio.mat_v2_lift_glsl_to_graph(emit14, &cat14, "Iter14Mat", context.allocator)
		defer mat_studio.mat_graph_v2_destroy(&lifted14)
		testing.expect(t, ok_l14, "lifted GLSL must parse cleanly")
		got_int, got_bool, got_uint := false, false, false
		for n in lifted14.nodes {
			if n.kind == .Uniform_Param {
				if n.var_name == "steps" && n.value_type == .Int do got_int = true
				if n.var_name == "enable_fx" && n.value_type == .Bool do got_bool = true
				if n.var_name == "mask_bits" && n.value_type == .UInt do got_uint = true
			}
		}
		testing.expectf(t, got_int && got_bool && got_uint, "round-trip lift must preserve @type(int/bool/uint) (int=%v bool=%v uint=%v)", got_int, got_bool, got_uint)
	}

	// D. Domain 3: Audio OOB bus clamp, Text reset_Text, HTWG0004 nested_owned preservation, odin_intel validation & shadowing.
	{
		bad_bus := audio.Audio_Bus_Kind(99)
		_ = audio.audio_bus_get_volume(bad_bus)
		_ = audio.audio_bus_is_muted(bad_bus)
		_ = audio.audio_bus_effective_gain(bad_bus)
		testing.expect_value(t, audio.audio_bus_name(bad_bus), "SFX")
		src_comp: audio.AudioSource
		src_comp.bus = bad_bus
		audio.on_validate_AudioSource(&src_comp)
		testing.expect_value(t, src_comp.bus, audio.Audio_Bus_Kind.SFX)

		tx: text.Text
		text.reset_Text(&tx)
		tx.text = strings.clone("DirtyText")
		tx.font_style = {.Bold, .Italic}
		tx.character_spacing = 12.5
		tx.margins = {1, 2, 3, 4}
		text.reset_Text(&tx)
		testing.expect(t, tx.text == "" && tx.font_style == {} && tx.character_spacing == 0 && tx.margins == {},
			"reset_Text must free text and zero all non-default fields")

		// HTWG0004 nested_owned preservation + exclusion from s.local_ids
		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}
		root_h := engine.Transform_Handle(tc.scene.root.handle)
		child_h := engine.transform_new("NestedProxy", root_h)
		if ct := engine.pool_get(&tc.world.transforms, engine.Handle(child_h)); ct != nil {
			ct.nested_owned = true
		}
		_, lt := engine.transform_get_or_add_comp(child_h, engine.Light)
		if lt != nil {
			lt.nested_owned = true
			lt.intensity = 4.25
		}
		snap_bytes, ok_enc := engine.wg_snapshot_encode_bytes(tc.scene, context.temp_allocator, true)
		testing.expect(t, ok_enc && len(snap_bytes) > 0, "HTWG0004 encode must succeed")
		if ok_enc {
			reloaded := engine.wg_snapshot_load_single(snap_bytes)
			testing.expect(t, reloaded != nil, "HTWG0004 decode must succeed")
			if reloaded != nil {
				tc.scene = reloaded
				found_nested_t := false
				found_nested_c := false
				nested_t_lid: engine.Local_ID = 0
				nested_c_lid: engine.Local_ID = 0
				it := engine.pool_iterator(&tc.world.transforms)
				for tr, h in engine.pool_next(&it) {
					if tr.scene != reloaded || tr.name != "NestedProxy" do continue
					found_nested_t = tr.nested_owned
					nested_t_lid = tr.local_id
					th := h
					th.type_key = .Transform
					_, rlt := engine.transform_get_comp(engine.Transform_Handle(th), engine.Light)
					if rlt != nil {
						found_nested_c = rlt.nested_owned
						nested_c_lid = rlt.local_id
					}
				}
				testing.expect(t, found_nested_t && found_nested_c, "HTWG0004 must preserve nested_owned on both Transform and CompData")
				t_in_map := engine.bimap_has(&reloaded.local_ids, nested_t_lid)
				c_in_map := engine.bimap_has(&reloaded.local_ids, nested_c_lid)
				testing.expect(t, !t_in_map && !c_in_map, "nested_owned transforms/components must stay out of Scene.local_ids")
			}
		}

		// odin_intel identifier validation + shadowing RHS `x := x + 1` + unresolved selector abort
		testing.expect(t, !intel.is_valid_rename_ident("for") && !intel.is_valid_rename_ident("struct") && !intel.is_valid_rename_ident("1bad") && intel.is_valid_rename_ident("good_id_1"),
			"is_valid_rename_ident must reject keywords/invalid ids and accept valid Odin identifiers")

		src_sh := `package iter14_sh
S :: struct { a: int }
f :: proc(x: int, s: S) {
	x := x + 1
	_ = x
	_ = s.missing
}
`
		doc14: intel.Document
		testing.expect(t, intel.document_init(&doc14, "iter14_sh.odin", context.allocator), "doc14 init")
		defer intel.document_destroy(&doc14, context.allocator)
		_ = intel.document_update(&doc14, src_sh, 1)
		param_x := strings.index(src_sh, "x: int")
		p_sh, ok_sh := intel.plan_workspace_rename(&doc14, nil, nil, param_x, "outer_x", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_sh && p_sh.total_edits == 2, "outer param x rename must touch param decl AND RHS of `x := x + 1` (2 sites), got %d", p_sh.total_edits)
		miss_off := strings.index(src_sh, "missing")
		p_ms, _ := intel.plan_workspace_rename(&doc14, nil, nil, miss_off, "renamed", nil, nil, context.temp_allocator)
		testing.expect_value(t, p_ms.total_edits, 0)
	}

	// E. Domain 1: CSG `.Ghoul_Bone` small-bone recorded_blasts rebuild must NOT vaporize hull.
	{
		vol: cad_csg.CSGVolume
		cad_csg.reset_CSGVolume(&vol)
		defer cad_csg.cleanup_CSGVolume(&vol)
		vol.kind = .Ghoul_Bone
		_ = cad_csg.csg_volume_add_brush(&vol, "HandBone", .Add, .Box, {0, 0, 0}, {0.10, 0.08, 0.12}, 0, {220, 200, 180, 255}, false, true)
		append(&vol.recorded_blasts, cad_csg.CSG_Recorded_Blast{
			local_pos  = {0.06, 0, 0},
			radius     = 0.03,
			local_half = {0.03, 0.03, 0.03},
			seed       = 42,
			has_stamp  = true,
		})
		cad_csg.csg_volume_rebuild(&vol)
		total_hulls := 0
		for _, ch in vol.chunks {
			total_hulls += len(ch.destructible_hulls) + len(ch.indestructible_hulls)
		}
		testing.expect(t, total_hulls > 0, ".Ghoul_Bone small bone rebuild with recorded blast must NOT vaporize the bone hull")
	}
}

@(test)
test_v01_iter15_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 4: case-insensitive `.meta` check, path containment boundary, and block-comment/tab package parsing.
	{
		testing.expect(t, engine.path_has_meta_suffix("foo.meta") && engine.path_has_meta_suffix("foo.META") && !engine.path_has_meta_suffix("foo.scene"),
			"path_has_meta_suffix must match .meta case-insensitively")
		testing.expect(t, engine.os_path_within_dir("C:/proj/assets/a.scene", "C:/proj"),
			"os_path_within_dir must accept strict child path")
		testing.expect(t, !engine.os_path_within_dir("C:/proj2/assets/a.scene", "C:/proj"),
			"os_path_within_dir must reject sibling prefix collision")
		pkg, _, ok_pkg := engine.extract_odin_package_name("/* leading comment */\npackage\tmy_pkg\n", context.temp_allocator)
		testing.expectf(t, ok_pkg && pkg == "my_pkg", "extract_odin_package_name must parse after block comment + tab (got '%s')", pkg)
	}

	// B. Domain 3: odin_intel cursor-on-RHS of `x := x + 1`, nested Proc_Lit isolation, primitive/builtin rejection;
	//    and HTWG0004 INSTANCE_LID_BIT registration in Scene.local_ids.
	{
		src_i15 := `package iter15_intel
f :: proc(x: int) {
	x := x + 1
	inner := proc() {
		x := 99
		_ = x
	}
	_ = inner
	_ = len("abc")
}
`
		doc15: intel.Document
		testing.expect(t, intel.document_init(&doc15, "iter15_intel.odin", context.allocator), "doc15 init")
		defer intel.document_destroy(&doc15, context.allocator)
		_ = intel.document_update(&doc15, src_i15, 1)

		// Cursor on RHS `x` in `x := x + 1` must rename outer param `x` (param decl + RHS = 2 sites), never inner shadow!
		rhs_x := strings.index(src_i15, "x + 1")
		p_rhs, ok_rhs := intel.plan_workspace_rename(&doc15, nil, nil, rhs_x, "outer_x", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_rhs && p_rhs.total_edits == 2, "RHS of `x := x + 1` must target outer param x (2 edits), got %d", p_rhs.total_edits)

		// Cursor on `int` primitive and `len` builtin must refuse rename (0 edits).
		int_off := strings.index(src_i15, "int")
		p_int, _ := intel.plan_workspace_rename(&doc15, nil, nil, int_off, "my_int", nil, nil, context.temp_allocator)
		testing.expect_value(t, p_int.total_edits, 0)
		len_off := strings.index(src_i15, "len")
		p_len, _ := intel.plan_workspace_rename(&doc15, nil, nil, len_off, "my_len", nil, nil, context.temp_allocator)
		testing.expect_value(t, p_len.total_edits, 0)

		// HTWG0004: nested_owned transform with INSTANCE_LID_BIT MUST be registered in Scene.local_ids.
		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}
		root_h := engine.Transform_Handle(tc.scene.root.handle)
		inst_h := engine.transform_new("InstNode", root_h)
		inst_lid := engine.Local_ID(42) | engine.INSTANCE_LID_BIT
		if it_t := engine.pool_get(&tc.world.transforms, engine.Handle(inst_h)); it_t != nil {
			it_t.nested_owned = true
			it_t.local_id = inst_lid
		}
		snap15, ok_s15 := engine.wg_snapshot_encode_bytes(tc.scene, context.temp_allocator, true)
		testing.expect(t, ok_s15 && len(snap15) > 0, "HTWG0004 encode with INSTANCE_LID_BIT must succeed")
		if ok_s15 {
			rel15 := engine.wg_snapshot_load_single(snap15)
			testing.expect(t, rel15 != nil, "HTWG0004 decode with INSTANCE_LID_BIT must succeed")
			if rel15 != nil {
				tc.scene = rel15
				testing.expect(t, engine.bimap_has(&rel15.local_ids, inst_lid),
					"INSTANCE_LID_BIT nested transform must be registered in Scene.local_ids after HTWG0004 reload")
			}
		}
	}

	// C. Domain 2: bit_field endian/128-bit size, bodin_ast_lifter unescape + rich fields + non-u8 bit_set +
	//    transpiler hygiene + Material V2 for-init shadowing & coercion preservation.
	{
		testing.expect_value(t, engine.vg_bit_field_byte_size(engine.VG_Bit_Field_Decl{backing_type = "u64le"}), 8)
		testing.expect_value(t, engine.vg_bit_field_byte_size(engine.VG_Bit_Field_Decl{backing_type = "u128be"}), 16)
		testing.expect_value(t, engine.vg_bit_field_byte_size(engine.VG_Bit_Field_Decl{backing_type = "int"}), 8)

		src_bp15 := `package iter15_bp

Wide_Flag :: enum u16 {
	A = 0,
	B = 1,
}
Wide_Flags :: bit_set[Wide_Flag; u16]

Base_Mix :: struct {
	hp: f32,
}

Rich_Rec :: struct {
	ptr_f:   ^f32,
	fixed_a: [MAX_SLOTS]f32,
	nested:  [dynamic][3]i32,
	count:   int,
	inline_b: bit_set[Wide_Flag; u16],
}

Iter15_State :: struct {
	using base: Base_Mix,
	flags:      Wide_Flags,
	msg:        string,
}

@(event = "init")
on_init :: proc(st: ^Iter15_State) {
	st.msg = "line1\n\"quoted\""
}
`
		g15: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g15)
		d15, ok_l15 := engine.vg_lift_odin_source_to_graph(&g15, src_bp15, "iter15_bp", context.temp_allocator)
		testing.expectf(t, ok_l15 && len(d15) == 0, "iter15 rich script must lift cleanly (ok=%v diags=%d)", ok_l15, len(d15))
		em15, _ := vs.transpile_graph_to_odin(&g15, context.temp_allocator)
		testing.expect(t, strings.contains(em15, "using base: Base_Mix"), "State `using` field must round-trip")
		testing.expect(t, strings.contains(em15, "ptr_f: ^f32"), "pointer struct field must preserve ^f32")
		testing.expect(t, strings.contains(em15, "[MAX_SLOTS]f32"), "non-literal fixed array length must be preserved")
		testing.expect(t, strings.contains(em15, "[dynamic][3]i32"), "nested container field must be preserved")
		testing.expect(t, strings.contains(em15, "count: int"), "int struct field must stay int")
		testing.expect(t, strings.contains(em15, "bit_set[Wide_Flag; u16]"), "inline u16 bit_set must be preserved")
		testing.expect(t, strings.contains(em15, `"line1\n\"quoted\""`), "escaped string literal must not double-escape")
		testing.expect(t, !strings.contains(em15, `\\n`), "escaped string literal must not contain double backslash")

		// Material Studio V2: for-init shadowing, comma decl, coercion preservation, and mat_graph_v2_can_connect.
		cat15: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat15)
		mat_studio.glsl_catalog_refresh(&cat15, "assets/shaders/lib", context.allocator)
		gm15: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&gm15)
		mat_studio.mat_graph_v2_make_default(&gm15, &cat15, "Iter15Mat", context.allocator)
		u_id := mat_studio.mat_graph_v2_add_uniform_node(&gm15, "steps", .Int, {3, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_custom_block(&gm15, "ScopeBlock",
			"float acc = float(in_surf.uv.x >= 0.5) + float(int(in_surf.time));\nfor (int steps = 0; steps < 4; steps++) { acc += float(steps); }\nint a = 0, steps = steps + 1;\nout_surf.roughness = acc + float(steps);", "", {})
		em_m15, ok_m15, _ := mat_studio.mat_v2_emit_glsl(&gm15, &cat15, context.temp_allocator)
		testing.expect(t, ok_m15, "Material V2 emit must succeed")
		testing.expect(t, strings.contains(em_m15, "for (int steps = 0; steps < 4; steps++)"), "for-init shadowed `steps` must stay untouched")
		testing.expect(t, strings.contains(em_m15, "int a = 0, steps = int(round(haati_ubo.steps)) + 1;"), "comma decl must rewrite RHS UBO read to haati_ubo.steps while keeping LHS decl")
		testing.expect(t, strings.contains(em_m15, "float(in_surf.uv.x >= 0.5)"), "user float(bool) coercion must be preserved verbatim")
		testing.expect(t, strings.contains(em_m15, "float(int(in_surf.time))"), "user float(int(...)) cast must be preserved verbatim")
		testing.expect(t, !mat_studio.mat_graph_v2_can_connect(&gm15, u_id, 0, u_id, 0), "mat_graph_v2_can_connect must reject self-connection")
	}

	// D. Domain 1: CSG allow_vaporize=false small authored brush + 8mm runtime_hulls survival +
	//    blast_async_gen bump + non-uniform negative-scale bend warp + armature singular scale guard.
	{
		vol: cad_csg.CSGVolume
		cad_csg.reset_CSGVolume(&vol)
		defer cad_csg.cleanup_CSGVolume(&vol)
		g0 := vol.blast_async_gen
		// Thin 10mm plate with a small authored `.Subtract` notch must NOT vaporize the hull.
		_ = cad_csg.csg_volume_add_brush(&vol, "ThinPlate", .Add, .Box, {0, 0, 0}, {0.5, 0.010, 0.5}, 0, {200, 200, 200, 255}, false, true)
		_ = cad_csg.csg_volume_add_brush(&vol, "Notch", .Subtract, .Box, {0.4, 0, 0}, {0.2, 0.05, 0.2}, 0, {200, 200, 200, 255}, false, true)
		cad_csg.csg_volume_rebuild(&vol)
		testing.expect(t, vol.blast_async_gen > g0, "csg_volume_rebuild must bump blast_async_gen to invalidate stale async blasts")
		total_h := 0
		for _, ch in vol.chunks {
			total_h += len(ch.destructible_hulls) + len(ch.indestructible_hulls)
		}
		testing.expect(t, total_h > 0, "authored 10mm plate with .Subtract brush must survive without vaporization")

		st := cad_csg.CSG_Soft_Deform_Stamp{
			mode          = .Bend_Beam,
			local_pos     = {0, 0, 0},
			local_normal  = {0, 1, 0},
			bend_axis     = {1, 0, 0},
			radius        = 0.5,
			plastic_depth = 0.2,
		}
		warp, w_ok := cad_csg.csg_deform_stamp_to_bend_warp(st, {-2.0, 1.0, 1.0})
		testing.expect(t, w_ok && !math.is_nan(warp.half_span) && warp.half_span > 0.5,
			"csg_deform_stamp_to_bend_warp must scale cleanly under negative/non-uniform volume scale")

		// Singular zero-scale actor must return false cleanly from armature_set_bone_rest_pose (no NaN/Inf).
		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}
		root_h := engine.Transform_Handle(tc.scene.root.handle)
		act_h := engine.transform_new("ZeroActor", root_h)
		if at := engine.pool_get(&tc.world.transforms, engine.Handle(act_h)); at != nil {
			at.scale = {0, 0, 0}
		}
		_, adm := engine.transform_get_or_add_comp(act_h, crig.ArmatureDeformedMesh)
		if adm != nil {
			bh, b_ok := crig.armature_add_child_bone(adm, act_h, "CustomBone", {0, 1, 0})
			testing.expect(t, b_ok && bh != {}, "armature_add_child_bone under singular actor must not crash")
			testing.expect(t, !crig.armature_set_bone_rest_pose(adm, bh),
				"armature_set_bone_rest_pose under singular zero-scale actor must return false")
		}
	}
}

@(test)
test_v01_iter16_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 4: UTF-8 BOM + nested `/* /* */ */` block comments in `extract_odin_package_span`.
	{
		bom_src := "\xef\xbb\xbf/* outer /* nested */ comment */\n// line comment\npackage demo_bom_pkg\n"
		pkg, ln, _, _, ok_pkg := engine.extract_odin_package_span(bom_src, context.temp_allocator)
		testing.expectf(t, ok_pkg && pkg == "demo_bom_pkg" && ln == 3,
			"extract_odin_package_span must skip BOM & nested block comments (ok=%v pkg=%q ln=%d)", ok_pkg, pkg, ln)
	}

	// B. Domain 3: `odin_intel` `plan_extract_procedure` field-mutation by-ptr (`st.hp += 5`) on mutable local.
	{
		src_ext := `package iter16_ext
Stats :: struct { hp: int }
apply_hit :: proc() -> int {
	st := Stats{}
	st.hp += 5
	return st.hp
}
`
		doc: intel.Document
		testing.expect(t, intel.document_init(&doc, "iter16_ext.odin", context.allocator), "doc init")
		defer intel.document_destroy(&doc, context.allocator)
		_ = intel.document_update(&doc, src_ext, 1)
		sel_s := strings.index(src_ext, "st.hp += 5")
		sel_e := sel_s + len("st.hp += 5")
		act, ok_a := intel.plan_extract_procedure(&doc, nil, nil, sel_s, sel_e, "bump_hp", context.temp_allocator)
		testing.expect(t, ok_a && len(act.edits) >= 2, "plan_extract_procedure must succeed on field mutation")
		if ok_a && len(act.edits) >= 2 {
			combined := strings.concatenate({act.edits[0].new_text, "\n", act.edits[1].new_text}, context.temp_allocator)
			testing.expectf(t, strings.contains(combined, "st: ^Stats") && strings.contains(combined, "&st"),
				"field mutation inside extracted selection must pass `st` by pointer (`^Stats` / `&st`), got:\n%s", combined)
		}
	}

	// C. Domain 2: Long-string (>64B) `component_get_field_slot` / `component_set_field_slot` self-alias safety,
	//    `.BitSet_U8` 64-bit `slot_read_u64`, `[3]u8` `vg_bit_field_size_align`, `is_using` + enum backing/values + `^T` return round-trip,
	//    and AST-scoped import hygiene (shadowed `move.x` must NOT inject `import move`).
	{
		s64 := hot.Hot_Slot{pin_type = .BitSet_U8, pass_mode = .Copy_Value, val_u64 = (u64(1) << 42) | u64(1)}
		testing.expectf(t, hot.slot_read_u64(&s64) == ((u64(1) << 42) | u64(1)),
			"slot_read_u64 must preserve full 64-bit .BitSet_U8 mask (got 0x%x)", hot.slot_read_u64(&s64))

		bf := engine.VG_Bit_Field_Decl{name = "Packed3", backing_type = "[3]u8"}
		sz, al := engine.vg_bit_field_size_align(bf)
		testing.expectf(t, sz == 3 && al == 1, "vg_bit_field_size_align([3]u8) must be (3, 1), got (%d, %d)", sz, al)

		src_bp := `package iter16_bp
Mode :: enum u16 {
	Idle = 1,
	Dash = 4,
}
BP_State :: struct {
	using meta: Mode,
	vel: [3]f32,
}
get_ptr :: proc(st: ^BP_State) -> ^BP_State {
	move := st.vel
	_ = move.x
	return st
}
`
		g16: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g16)
		_, ok_l := engine.vg_lift_odin_source_to_graph(&g16, src_bp, "iter16_bp")
		testing.expect(t, ok_l, "iter16_bp lift must succeed")
		b3 := engine.vg_serialize_bodin_v3(&g16, {}, 1.0, 0, context.temp_allocator)
		g16_rt: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g16_rt)
		_, _, _, ok_p := engine.vg_parse_bodin_v3(&g16_rt, b3)
		testing.expect(t, ok_p, "bodin v3 round-trip must succeed")
		got_using, got_enum_meta := false, false
		for v in g16_rt.variables {
			if v.name == "meta" && v.is_using do got_using = true
		}
		for ed in g16_rt.enums {
			if ed.name == "Mode" && ed.backing_type == "u16" && len(ed.variant_values) >= 2 && ed.variant_values[1] == "4" {
				got_enum_meta = true
			}
		}
		testing.expect(t, got_using, "VG_Var_Decl.is_using must round-trip in .bodin V3")
		testing.expect(t, got_enum_meta, "VG_Enum_Decl backing_type & variant_values must round-trip in .bodin V3")

		em16, _ := vs.transpile_graph_to_odin(&g16_rt, context.temp_allocator)
		testing.expect(t, strings.contains(em16, "Mode :: enum u16") && strings.contains(em16, "Dash = 4"),
			"transpiler must emit enum backing_type and explicit variant values")
		testing.expect(t, strings.contains(em16, "-> ^BP_State") || strings.contains(em16, ": ^BP_State"),
			"transpiler must preserve pointer return ^BP_State")
		testing.expect(t, !strings.contains(em16, "import move "),
			"shadowed local `move.x` must NOT trigger bogus `import move` injection")

		// Material V2 named `haati_ubo` + user `struct` local shadowing.
		cat16: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat16)
		mat_studio.glsl_catalog_refresh(&cat16, "assets/shaders/lib", context.allocator)
		gm16: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&gm16)
		mat_studio.mat_graph_v2_make_default(&gm16, &cat16, "Iter16Mat", context.allocator)
		_ = mat_studio.mat_graph_v2_add_uniform_node(&gm16, "steps", .Int, {2, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_custom_block(&gm16, "StructShadow",
			"struct MyBox { float v; };\nMyBox steps;\nsteps.v = float(in_surf.uv.x);\nout_surf.roughness = steps.v;", "", {})
		em_m16, ok_m16, _ := mat_studio.mat_v2_emit_glsl(&gm16, &cat16, context.temp_allocator)
		testing.expect(t, ok_m16 && strings.contains(em_m16, "} haati_ubo;"),
			"MaterialUBO must be emitted as named interface block `} haati_ubo;`")
		testing.expect(t, strings.contains(em_m16, "MyBox steps;\n") && !strings.contains(em_m16, "int(round(haati_ubo.steps)).v"),
			"user-defined struct local `MyBox steps;` must shadow UBO `steps`")
	}

	// D. Domain 1: CSG passive physics sync preserves user BoxCollider while suppressing via callback,
	//    `csg_volume_rebuild` bumps BOTH `blast_async_gen` and `csg_tri_async_gen`,
	//    and negative-scale bend warp preserves axis sign + long-string component slot round-trip.
	{
		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}
		root_h := engine.Transform_Handle(tc.scene.root.handle)
		ent_h := engine.transform_new("CSG_Suppressed_Box", root_h)
		_, box_c := engine.transform_get_or_add_comp(ent_h, physics3d.BoxCollider)
		_, vol_c := engine.transform_get_or_add_comp(ent_h, cad_csg.CSGVolume)
		testing.expect(t, box_c != nil && vol_c != nil, "BoxCollider and CSGVolume must coexist on entity")
		if vol_c != nil {
			b_gen0 := vol_c.blast_async_gen
			t_gen0 := vol_c.csg_tri_async_gen
			_ = cad_csg.csg_volume_add_brush(vol_c, "Block", .Add, .Box, {0, 0, 0}, {1, 1, 1}, 0, {200, 200, 200, 255}, false, true)
			cad_csg.csg_volume_rebuild(vol_c)
			testing.expect(t, vol_c.blast_async_gen > b_gen0 && vol_c.csg_tri_async_gen > t_gen0,
				"csg_volume_rebuild must bump both blast_async_gen and csg_tri_async_gen")
			_, box_after := engine.transform_get_comp(ent_h, physics3d.BoxCollider)
			testing.expect(t, box_after != nil, "csg_volume_rebuild must NOT destroy user BoxCollider")
			testing.expect(t, physics3d.owner_has_active_csg_volume != nil && physics3d.owner_has_active_csg_volume(&tc.world, ent_h),
				"physics3d.owner_has_active_csg_volume must suppress primitive collider while CSGVolume is active")
		}

		// Negative-scale bend warp sign preservation.
		st_neg := cad_csg.CSG_Soft_Deform_Stamp{
			mode          = .Bend_Beam,
			local_pos     = {1.0, 0.0, 0.0},
			local_normal  = {0.0, 1.0, 0.0},
			bend_axis     = {1.0, 0.0, 0.0},
			radius        = 0.5,
			plastic_depth = 0.2,
		}
		w_neg, ok_wn := cad_csg.csg_deform_stamp_to_bend_warp(st_neg, {-2.0, 1.0, 1.0})
		testing.expectf(t, ok_wn && w_neg.pivot.x < -1.5 && w_neg.beam_axis.x < -0.5,
			"negative scale must mirror bend warp pivot & beam_axis sign (got pivot=%v axis=%v)", w_neg.pivot, w_neg.beam_axis)

		// Long-string (>64B) component field slot self-alias safety (no UAF, no leak).
		_, rt := engine.transform_get_or_add_comp(ent_h, text.Text)
		if rt != nil {
			long_txt := strings.repeat("Haati_Iter16_LongString_NoSelfAliasUAF_", 3)
			defer delete(long_txt)
			delete(rt.text)
			rt.text = strings.clone(long_txt)
			got_slot, ok_get := engine.component_get_field_slot(ent_h, "Text", "text")
			testing.expect(t, ok_get && got_slot.pin_type == .String, "component_get_field_slot must read Text.text")
			ok_set := engine.component_set_field_slot(ent_h, "Text", "text", &got_slot)
			testing.expect(t, ok_set && rt.text == long_txt, "self-assigning long (>64B) string slot must survive without UAF")
		}
	}
}

@(test)
test_v01_iter17_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 4: Fail-closed Windows NT/device path prefix parsing + drive-relative write jail.
	{
		_, ok_gr := engine.os_strip_device_prefix(`\\?\GLOBALROOT\Device\HarddiskVolume1\Windows\win.ini`, context.temp_allocator)
		testing.expect(t, !ok_gr, "os_strip_device_prefix must reject \\\\?\\GLOBALROOT\\...")
		_, ok_vol := engine.os_strip_device_prefix(`\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\foo.txt`, context.temp_allocator)
		testing.expect(t, !ok_vol, "os_strip_device_prefix must reject \\\\?\\Volume{...}\\...")
		_, ok_dev := engine.os_strip_device_prefix(`\\.\PhysicalDrive0`, context.temp_allocator)
		testing.expect(t, !ok_dev, "os_strip_device_prefix must reject \\\\.\\ device paths")
		_, ok_rel := engine.os_strip_device_prefix(`\\?\C:relpath`, context.temp_allocator)
		testing.expect(t, !ok_rel, "os_strip_device_prefix must reject drive-relative \\\\?\\C:relpath")
		clean_drv, ok_drv := engine.os_strip_device_prefix(`\\?\C:\Temp\foo.odin`, context.temp_allocator)
		testing.expectf(t, ok_drv && clean_drv == `C:\Temp\foo.odin`,
			"os_strip_device_prefix must accept \\\\?\\C:\\... (ok=%v got=%q)", ok_drv, clean_drv)
		testing.expect(t, !engine.path_is_writable_in_active_project(`\\?\GLOBALROOT\Device\HarddiskVolume1\evil.txt`, allow_leaf_symlink = true),
			"path_is_writable_in_active_project must fail closed on GLOBALROOT device paths")
	}

	// B. Domain 3: `plan_extract_procedure` slice-element mutation (must NOT take `&arr` of param),
	//    recursive type qualification (`[]u8` must NOT become `[]pkg.u8`), and block-scoped shadowing.
	{
		src_s := `package iter17_ext
mutate_slice :: proc(arr: []int, buf: []u8) {
	arr[0] = 42
	_ = len(buf)
}
`
		doc: intel.Document
		testing.expect(t, intel.document_init(&doc, "iter17_ext.odin", context.allocator), "doc init")
		defer intel.document_destroy(&doc, context.allocator)
		_ = intel.document_update(&doc, src_s, 1)
		sel_s := strings.index(src_s, "arr[0] = 42")
		sel_e := strings.index(src_s, "_ = len(buf)") + len("_ = len(buf)")
		act, ok_a := intel.plan_extract_procedure(&doc, nil, nil, sel_s, sel_e, "set_first", context.temp_allocator)
		testing.expect(t, ok_a && len(act.edits) >= 2, "plan_extract_procedure must succeed on slice param mutation")
		if ok_a && len(act.edits) >= 2 {
			combined := strings.concatenate({act.edits[0].new_text, "\n", act.edits[1].new_text}, context.temp_allocator)
			testing.expectf(t, !strings.contains(combined, "&arr") && !strings.contains(combined, "^[]int"),
				"mutating slice param element `arr[0] = 42` must pass slice by value, not `&arr`:\n%s", combined)
			testing.expectf(t, strings.contains(combined, "buf: []u8") && !strings.contains(combined, ".u8"),
				"primitive element type `[]u8` must never be package-qualified:\n%s", combined)
		}
	}

	// C. Domain 2: Material V2 `already_ubo_wrapped` bool UBO + cross-block local shadow,
	//    For_Loop `.Condition` with wired `Index` (`i_<uid>`), muted passthrough helper, and lifter param shadowing.
	{
		cat17: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat17)
		mat_studio.glsl_catalog_refresh(&cat17, "assets/shaders/lib", context.allocator)
		gm17: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&gm17)
		mat_studio.mat_graph_v2_make_default(&gm17, &cat17, "Iter17Mat", context.allocator)
		_ = mat_studio.mat_graph_v2_add_uniform_node(&gm17, "flag", .Bool, {1, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_uniform_node(&gm17, "steps", .Int, {3, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_custom_block(&gm17, "BoolAndShadowA",
			"if (flag >= 0.5) { out_surf.metallic = 1.0; }\nint steps = steps + 1;\nout_surf.roughness = float(steps);", "steps", .Int)
		_ = mat_studio.mat_graph_v2_add_custom_block(&gm17, "ShadowB",
			"steps = 4;\nout_surf.ao = float(steps);", "", .Unknown)
		em_m17, ok_m17, _ := mat_studio.mat_v2_emit_glsl(&gm17, &cat17, context.temp_allocator)
		testing.expect(t, ok_m17, "mat_v2_emit_glsl must succeed")
		testing.expectf(t, strings.contains(em_m17, "if (haati_ubo.flag >= 0.5)"),
			"bool UBO already wrapped in `>= 0.5` must emit `haati_ubo.flag >= 0.5`")
		testing.expectf(t, strings.contains(em_m17, "int steps_2 = int(round(haati_ubo.steps)) + 1;") && strings.contains(em_m17, "steps_2 = 4;"),
			"renamed shadowing local `steps -> steps_2` must propagate to subsequent custom blocks, got:\n%s", em_m17)

		// Muted passthrough single helper contract.
		testing.expect(t, engine.vg_muted_passthrough_exec_pin(.For_Loop) == 2, "For_Loop muted passthrough is Completed (2)")
		testing.expect(t, engine.vg_muted_passthrough_exec_pin(.Delay_Timer) == 1, "Delay_Timer muted passthrough is Completed (1)")
		testing.expect(t, engine.vg_muted_passthrough_exec_pin(.Branch_If) == -1, "Branch_If muted passthrough is halt (-1)")
		testing.expect(t, engine.vg_muted_passthrough_exec_pin(.Switch_Value) == -1, "Switch_Value muted passthrough is halt (-1)")

		// For_Loop `.Condition` with wired `Index` must declare `i_<uid>`.
		src_fc := `package iter17_for_cond
BP_State :: struct {
	keep_going: bool,
	out_idx:    int,
}
@(event = "update")
on_update :: proc(st: ^BP_State) {
	for st.keep_going {
		st.out_idx = 0
	}
}
`
		g_fc: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_fc)
		_, ok_fc := engine.vg_lift_odin_source_to_graph(&g_fc, src_fc, "iter17_for_cond")
		testing.expect(t, ok_fc, "iter17_for_cond must lift")
		fl_uid := 0
		for &n in g_fc.nodes {
			if n.kind == .For_Loop {
				fl_uid = n.uid
				n.for_mode = .Condition
			}
		}
		for &n in g_fc.nodes {
			if n.kind == .Set_Variable && n.var_name == "out_idx" && len(n.inputs) > 1 {
				append(&g_fc.wires, engine.VG_Wire{from_uid = fl_uid, from_pin = 1, to_uid = n.uid, to_pin = 1})
			}
		}
		em_fc, _ := vs.transpile_graph_to_odin(&g_fc, context.temp_allocator)
		testing.expectf(t, strings.contains(em_fc, "for i_") && strings.contains(em_fc, "+= 1"),
			"For_Loop .Condition with wired Index must declare `i_<uid>` counter:\n%s", em_fc)

		// Lifter proc param shadowing State field (`st.health = health`).
		src_sh := `package iter17_shadow
BP_State :: struct {
	health: f32,
}
set_hp :: proc(st: ^BP_State, health: f32) {
	st.health = health
}
`
		g_sh: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_sh)
		_, ok_sh := engine.vg_lift_odin_source_to_graph(&g_sh, src_sh, "iter17_shadow")
		testing.expect(t, ok_sh, "param-shadowing proc must lift cleanly")
		em_sh, _ := vs.transpile_graph_to_odin(&g_sh, context.temp_allocator)
		testing.expectf(t, strings.contains(em_sh, "st.health = health"),
			"lifted+transpiled `st.health = health` must bind param `health`, not `st.health = st.health`:\n%s", em_sh)
	}

	// D. Domain 1: Global monotonic u64 CSG async gens across reset, non-destructive plane-clip miss,
	//    and negative-scale signed center + positive extents in `box_scaled` / `sphere_scaled`.
	{
		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}
		root_h := engine.Transform_Handle(tc.scene.root.handle)
		ent_h := engine.transform_new("CSG_Iter17", root_h)
		_, vol := engine.transform_get_or_add_comp(ent_h, cad_csg.CSGVolume)
		testing.expect(t, vol != nil, "CSGVolume added")
		if vol != nil {
			vol.kind = .Faker_Mesh
			fk0 := cad_csg.csg_ensure_faker(vol)
			b0 := vol.blast_async_gen
			t0 := vol.csg_tri_async_gen
			f0 := fk0.async_clip_gen
			cad_csg.reset_CSGVolume(vol)
			testing.expect(t, vol.blast_async_gen > b0 && vol.csg_tri_async_gen > t0 && cad_csg.csg_faker(vol) == nil,
				"reset_CSGVolume must advance monotonic u64 async gens and free optional faker_data")
			_ = f0
			// Build an L-shaped brush volume whose AABB has an empty top-right corner, then clip through that empty corner!
			_ = cad_csg.csg_volume_add_brush(vol, "ArmX", .Add, .Box, {0, 0, 0}, {4, 1, 1}, 0, {200, 200, 200, 255}, false, true)
			_ = cad_csg.csg_volume_add_brush(vol, "ArmY", .Add, .Box, {-1.5, 2, 0}, {1, 3, 1}, 0, {200, 200, 200, 255}, false, true)
			cad_csg.csg_volume_rebuild(vol)
			b_cnt_before := len(vol.brushes)
			// Plane `x + y = 3.2` cuts only the empty corner `{+2, +3.5}` of the overall AABB, missing both L-shape arms!
			n_norm := [3]f32{0.70710678, 0.70710678, 0}
			affected := cad_csg.csg_volume_clip_by_plane(vol, n_norm, 2.3, .Split_Both)
			testing.expectf(t, affected == 0 && len(vol.brushes) == b_cnt_before,
				"clip plane missing all actual hulls must return 0 and preserve vol.brushes (affected=%d brushes=%d)",
				affected, len(vol.brushes))
		}

		bc := physics3d.BoxCollider{size = {2, 4, 6}, center = {1, 2, 3}}
		bsz, bctr := physics3d.box_scaled(&bc, {-2, 1, -0.5})
		testing.expectf(t, bsz == {4, 4, 3} && bctr == {-2, 2, -1.5},
			"box_scaled must keep positive extents and signed center under negative scale (sz=%v ctr=%v)", bsz, bctr)
		sc := physics3d.SphereCollider{radius = 1.5, center = {1, -1, 2}}
		srad, sctr := physics3d.sphere_scaled(&sc, {-2, -1, -3})
		testing.expectf(t, abs(srad - 4.5) < 1e-4 && sctr == {-2, 1, -6},
			"sphere_scaled must keep positive radius and signed center under negative scale (r=%v ctr=%v)", srad, sctr)
	}
}

@(test)
test_v01_iter18_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 4: `hot_async_write_file` project jail enforcement & `sanitize_filename_segment`.
	{
		payload := [4]u8{1, 2, 3, 4}
		testing.expect(t, !engine.hot_async_write_file("../escape_iter18.bin", payload[:]),
			"hot_async_write_file must reject escaping relative path")
		testing.expect(t, !engine.hot_async_write_file(`C:\Windows\Temp\escape_iter18.bin`, payload[:]),
			"hot_async_write_file must reject external absolute path")
		safe_nm := engine.sanitize_filename_segment("CON", "Mesh", context.temp_allocator)
		testing.expectf(t, safe_nm != "CON" && len(safe_nm) > 0, "sanitize_filename_segment must escape reserved Windows names (got %q)", safe_nm)
	}

	// B. Domain 3: `plan_extract_procedure` scoped `after_sel` & `&arr` / `map` / `^T -> ^^T` mutation promotion,
	//    plus `GPU_VFX_Emitter` lifecycle / `_slot_bound` / `_preset_synced` / cleanup leak freedom.
	{
		src_ext := `package iter18_ext
Node :: struct { val: int }
work :: proc(cond: bool, other: ^Node) -> int {
	x := 1
	p := other
	m := make(map[int]int)
	x += 2
	p = other
	m[1] = x
	if cond {
		x := 99
		_ = x
	}
	_ = m
	_ = p
	return x
}
`
		doc: intel.Document
		testing.expect(t, intel.document_init(&doc, "iter18_ext.odin", context.allocator), "doc init")
		defer intel.document_destroy(&doc, context.allocator)
		_ = intel.document_update(&doc, src_ext, 1)
		sel_s := strings.index(src_ext, "x += 2")
		sel_e := strings.index(src_ext, "m[1] = x") + len("m[1] = x")
		act, ok_a := intel.plan_extract_procedure(&doc, nil, nil, sel_s, sel_e, "step_mut", context.temp_allocator)
		testing.expect(t, ok_a && len(act.edits) >= 2, "plan_extract_procedure must succeed")
		if ok_a && len(act.edits) >= 2 {
			combined := strings.concatenate({act.edits[0].new_text, "\n", act.edits[1].new_text}, context.temp_allocator)
			testing.expectf(t, strings.contains(combined, "x: ^int") && strings.contains(combined, "&x"),
				"inner-block `x := 99` must NOT mask outer `return x` read after selection:\n%s", combined)
			testing.expectf(t, strings.contains(combined, "p: ^^Node") && strings.contains(combined, "&p"),
				"reassigning pointer local `p = other` must promote `p` to `^^Node`:\n%s", combined)
			testing.expectf(t, strings.contains(combined, "m: ^map[int]int") && strings.contains(combined, "&m"),
				"map index write `m[1] = x` must promote `m` by pointer:\n%s", combined)
		}

		em: engine.GPU_VFX_Emitter
		engine.reset_GPU_VFX_Emitter(&em)
		testing.expect(t, !em._slot_bound && !em._preset_synced && em._runtime_slot == -1,
			"reset_GPU_VFX_Emitter must leave _slot_bound=false, _preset_synced=false, _runtime_slot=-1")
		em.contact_event_proc = strings.clone("on_spark_hit")
		em.impact_tag = strings.clone("VFX.Spark")
		engine.cleanup_GPU_VFX_Emitter(&em)
		testing.expect(t, em.contact_event_proc == "" && em.impact_tag == "" && em._runtime_slot == -1 && !em._slot_bound,
			"cleanup_GPU_VFX_Emitter must free strings and reset _runtime_slot to -1")
	}

	// C. Domain 2: Material Studio V2 `self_decl_seen` RHS + nested braceless `for`,
	//    Visual Script wide `bit_set`, `vg_enum_variant_value`, multi-arm `Sequence` cross-arm hoist,
	//    `Delay_Timer.Elapsed`, `EQS_Run_Query` i64 cast, `for &cam` shadow, and `is_odin_string` struct field.
	{
		cat18: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat18)
		mat_studio.glsl_catalog_refresh(&cat18, "assets/shaders/lib", context.allocator)
		gm18: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&gm18)
		mat_studio.mat_graph_v2_make_default(&gm18, &cat18, "Iter18Mat", context.allocator)
		_ = mat_studio.mat_graph_v2_add_uniform_node(&gm18, "i", .Int, {2, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_uniform_node(&gm18, "j", .Int, {3, 0, 0, 0}, {})
		_ = mat_studio.mat_graph_v2_add_custom_block(&gm18, "DeclA", "float val = 1.0;", "val", .Float)
		_ = mat_studio.mat_graph_v2_add_custom_block(&gm18, "DeclB", "float val = val + 2.0;\nval *= 3.0;\nfloat s = 0.0;\nfor (int i = 0; i < 2; i++)\n    for (int j = 0; j < 2; j++)\n        s += float(i + j);\nout_surf.roughness = val + s;", "val", .Float)
		em_m18, ok_m18, _ := mat_studio.mat_v2_emit_glsl(&gm18, &cat18, context.temp_allocator)
		testing.expect(t, ok_m18, "mat_v2_emit_glsl must succeed")
		testing.expectf(t, strings.contains(em_m18, "float val_2 = val + 2.0;") && strings.contains(em_m18, "val_2 *= 3.0;"),
			"renamed shadowing decl RHS must reference prior `val`, not uninitialized `val_2`:\n%s", em_m18)
		testing.expectf(t, strings.contains(em_m18, "s += float(i + j);"),
			"nested braceless `for` loops must preserve both `i` and `j` shadows without UBO rewrite:\n%s", em_m18)

		// Wide bit_set (>8 variants) + fixed-array custom base preservation + vg_enum_variant_value override.
		g18: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g18)
		g18.name = strings.clone("iter18_bp")
		g18.next_uid = 1
		wide_ed := engine.VG_Enum_Decl{
			name       = strings.clone("WideE"),
			has_bitset = true,
			variants   = make([dynamic]string, 10),
		}
		for idx in 0 ..< 10 {
			wide_ed.variants[idx] = strings.clone(idx == 0 ? "V0" : (idx == 9 ? "V9" : "Vm"))
		}
		append(&g18.enums, wide_ed)
		bt18, bsz18, bal18 := engine.vg_resolve_bitset_backing(&g18, "WideE")
		testing.expectf(t, bt18 == "u16" && bsz18 == 2 && bal18 == 2,
			"10-variant enum bit_set must resolve to (u16, 2, 2), got (%q, %d, %d)", bt18, bsz18, bal18)

		v_str_arr := engine.VG_Var_Decl{pin_type = .String, container_kind = .Fixed_Array, is_array = true, array_count = 0, custom_type_name = "string"}
		arr_ty := engine.vg_var_odin_type_ex(&g18, v_str_arr, context.temp_allocator)
		testing.expectf(t, arr_ty == "[8]string", "Fixed_Array string with array_count=0 must preserve string base (got %q)", arr_ty)

		sp_ed := engine.VG_Enum_Decl{
			name           = strings.clone("SparseE"),
			backing_type   = strings.clone("i32"),
			variants       = make([dynamic]string, 3),
			variant_values = make([dynamic]string, 3),
		}
		sp_ed.variants[0] = strings.clone("Neg");   sp_ed.variant_values[0] = strings.clone("-5")
		sp_ed.variants[1] = strings.clone("Next");  sp_ed.variant_values[1] = strings.clone("")
		sp_ed.variants[2] = strings.clone("Large"); sp_ed.variant_values[2] = strings.clone("300")
		append(&g18.enums, sp_ed)
		testing.expect_value(t, engine.vg_enum_variant_value(sp_ed, 0), i64(-5))
		testing.expect_value(t, engine.vg_enum_variant_value(sp_ed, 1), i64(-4))
		testing.expect_value(t, engine.vg_enum_variant_value(sp_ed, 2), i64(300))

		append(&g18.variables, engine.VG_Var_Decl{name = strings.clone("sp"), pin_type = .Enum_U8, custom_type_name = strings.clone("SparseE"), instance_editable = true})
		bb18: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb18)
		engine.vg_sync_blackboard(&g18, &bb18)
		engine.vg_apply_instance_overrides(&g18, &bb18, "sp=Large")
		testing.expect_value(t, bb18.slots[0].val_u64, u64(300))

		// Multi-arm Sequence cross-arm output + Delay_Timer Elapsed + EQS_Run_Query i64 + struct is_odin_string.
		sd18 := engine.VG_Struct_Decl{name = strings.clone("Rec18"), fields = make([dynamic]engine.VG_Struct_Field, 1)}
		sd18.fields[0] = engine.VG_Struct_Field{name = strings.clone("label"), pin_type = .String, is_odin_string = true}
		append(&g18.structs, sd18)
		append(&g18.variables, engine.VG_Var_Decl{name = strings.clone("did_hit"), pin_type = .Bool})
		append(&g18.variables, engine.VG_Var_Decl{name = strings.clone("elap"),    pin_type = .Float})
		append(&g18.variables, engine.VG_Var_Decl{name = strings.clone("qid"),     pin_type = .Int64})
		u_init := engine.vg_add_node(&g18, .Event_Init, {})
		u_seq  := engine.vg_add_node(&g18, .Sequence, {})
		u_ray  := engine.vg_add_node(&g18, .Physics_Raycast, {})
		u_del  := engine.vg_add_node(&g18, .Delay_Timer, {})
		u_eqs  := engine.vg_add_node(&g18, .EQS_Run_Query, {})
		u_s1   := engine.vg_add_node(&g18, .Set_Variable, {}, "did_hit")
		u_s2   := engine.vg_add_node(&g18, .Set_Variable, {}, "elap")
		u_s3   := engine.vg_add_node(&g18, .Set_Variable, {}, "qid")
		append(&g18.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_seq, to_pin = 0})
		append(&g18.wires, engine.VG_Wire{from_uid = u_seq,  from_pin = 0, to_uid = u_ray, to_pin = 0})
		append(&g18.wires, engine.VG_Wire{from_uid = u_ray,  from_pin = 0, to_uid = u_del, to_pin = 0})
		append(&g18.wires, engine.VG_Wire{from_uid = u_del,  from_pin = 0, to_uid = u_eqs, to_pin = 0})
		append(&g18.wires, engine.VG_Wire{from_uid = u_seq,  from_pin = 1, to_uid = u_s1,  to_pin = 0})
		append(&g18.wires, engine.VG_Wire{from_uid = u_s1,   from_pin = 0, to_uid = u_s2,  to_pin = 0})
		append(&g18.wires, engine.VG_Wire{from_uid = u_s2,   from_pin = 0, to_uid = u_s3,  to_pin = 0})
		append(&g18.wires, engine.VG_Wire{from_uid = u_ray,  from_pin = 1, to_uid = u_s1,  to_pin = 1})
		append(&g18.wires, engine.VG_Wire{from_uid = u_del,  from_pin = 2, to_uid = u_s2,  to_pin = 1})
		append(&g18.wires, engine.VG_Wire{from_uid = u_eqs,  from_pin = 1, to_uid = u_s3,  to_pin = 1})
		em18, _ := vs.transpile_graph_to_odin(&g18, context.temp_allocator)
		testing.expectf(t, strings.contains(em18, "label: string,"), "struct field with is_odin_string must emit `string`:\n%s", em18)
		testing.expectf(t, strings.contains(em18, "WideE_Set :: bit_set[WideE; u16]"), "10-variant enum bit_set decl must emit u16:\n%s", em18)
		testing.expectf(t, strings.contains(em18, "i64(hot.current_api()"), "EQS_Run_Query must cast u64 result to i64:\n%s", em18)
		testing.expectf(t, strings.contains(em18, ": bool\n") && strings.contains(em18, ": f32\n") && strings.contains(em18, ": i64\n"),
			"multi-arm Sequence must predeclare cross-arm outputs before arm blocks:\n%s", em18)

		// `for &cam in st.cameras` must shadow `cam` and NOT inject unused `import cam`.
		src_cam := `package iter18_cam
Cam_Item :: struct { fov: f32 }
BP_State :: struct { cameras: [2]Cam_Item }
@(event = "update")
on_update :: proc(st: ^BP_State) {
	for &cam in st.cameras {
		cam.fov = 60.0
	}
}
`
		g_cam: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_cam)
		_, ok_cam := engine.vg_lift_odin_source_to_graph(&g_cam, src_cam, "iter18_cam")
		testing.expect(t, ok_cam, "for &cam proc must lift")
		em_cam, _ := vs.transpile_graph_to_odin(&g_cam, context.temp_allocator)
		testing.expectf(t, !strings.contains(em_cam, "import cam "),
			"`for &cam in st.cameras` must shadow `cam` and NOT inject `import cam`:\n%s", em_cam)
	}

	// D. Domain 1: Negative-scale `.Faker_Mesh` SDF evaluation & `sdf_rope` multi-strand cut.
	{
		cube_pts := [8][3]f32{
			{-0.5, -0.5, -0.5}, { 0.5, -0.5, -0.5}, { 0.5,  0.5, -0.5}, {-0.5,  0.5, -0.5},
			{-0.5, -0.5,  0.5}, { 0.5, -0.5,  0.5}, { 0.5,  0.5,  0.5}, {-0.5,  0.5,  0.5},
		}
		cube_inds := [36]u32{
			0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7,
			0, 1, 5, 0, 5, 4, 2, 3, 7, 2, 7, 6,
			0, 4, 7, 0, 7, 3, 1, 2, 6, 1, 6, 5,
		}
		bm := sdf.sdf_bake_mesh_brickmap(cube_pts[:], cube_inds[:], 8, 2.0, true, context.allocator)
		testing.expect(t, bm != nil, "unit cube brickmap baked")
		if bm != nil {
			defer sdf.sdf_brickmap_destroy(bm, context.allocator)
			fm := sdf.SDF_Faker_Mesh_Data{
				mesh_sdf       = bm,
				mesh_rot       = 1,
				mesh_inv_rot   = 1,
				mesh_scale     = {-2.0, 2.0, 2.0},
				mesh_inv_scale = {-0.5, 0.5, 0.5},
				vol_scale      = {1, 1, 1},
				vol_inv_scale  = {1, 1, 1},
			}
			sh := sdf.SDF_Shape{kind = .Faker_Mesh, faker_mesh = &fm}
			d_out, _ := sdf.sdf_eval_local(&sh, {3.0, 0.0, 0.0})
			testing.expectf(t, d_out > 1.0 && !math.is_nan(d_out),
				"negative-scale .Faker_Mesh SDF distance outside box must remain positive (got %f)", d_out)
		}

		w_sdf := sdf.sdf_world_create()
		defer sdf.sdf_world_destroy(w_sdf)
		cid := sdf.sdf_add_cable(w_sdf, {0, 2, 0}, {4, 2, 0}, 8)
		testing.expect(t, cid != sdf.SDF_INVALID_BODY, "cable created")
		ok_c1 := sdf.sdf_cable_cut_segment(w_sdf, cid, 0, 4)
		testing.expect(t, ok_c1 && len(w_sdf.cables[cid].strands) == 2, "initial cut must yield 2 strands")
		cuts := sdf.sdf_cable_cut_by_plane(w_sdf, cid, {2, 2, 0}, {0, 1, 0}, 5.0)
		testing.expectf(t, cuts == 2 && len(w_sdf.cables[cid].strands) == 4,
			"plane intersecting both strands must cut both strands without skipping (cuts=%d strands=%d)",
			cuts, len(w_sdf.cables[cid].strands))
	}
}

@(test)
test_v01_iter19_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 4: File Explorer unlocks engine/core_components editing while still blocking external OS paths outside Engine & Project roots.
	{
		testing.expect(t, !fe.fe_is_protected_project_path("core_components/cad_csg/csg_runtime.odin"),
			"Core component scripts inside core_components/ must be unlocked for user editing")
		testing.expect(t, cs.is_engine_script_path("core_components/cad_csg/csg_runtime.odin"),
			"Core component scripts must still be classified as [ENGINE] for warning badges")
		testing.expect(t, fe.fe_is_protected_project_path("C:/Windows/Temp/outside_haati.txt"),
			"File Explorer must protect paths outside both Project and Haati_Engine roots")
	}

	// B. Domain 3: odinfmt matrix literals, Invert-if De Morgan + label/do, canvas CRLF diff,
	//    plan_organize_imports comment preservation, plan_extract_procedure local const guard.
	{
		mat_src := "package m\nN :: 3\nf :: proc() {\n\tm := matrix[3, N]f32{1,2,3,4,5,6,7,8,9}\n\tz := matrix[0, 3]f32{}\n\t_ = m; _ = z\n}\n"
		fmt_out := cs.format_odin_source_builtin(mat_src, false, context.temp_allocator)
		testing.expect(t, strings.contains(fmt_out, "matrix[3, N]f32"),
			"odinfmt must not panic on constant-identifier or zero-dim matrix composite literals")

		inv_src := "package p\nf :: proc(a, b, c: bool) {\n\tlbl: if (a && b) || c { A() } else { B() }\n}\n"
		doc_inv: intel.Document
		testing.expect(t, intel.document_init(&doc_inv, "inv.odin", context.allocator), "doc_inv init")
		defer intel.document_destroy(&doc_inv, context.allocator)
		_ = intel.document_update(&doc_inv, inv_src, 1)
		if_off := strings.index(inv_src, "if ")
		acts := intel.get_code_actions(&doc_inv, nil, nil, if_off, if_off, if_off, context.temp_allocator)
		inv_out := ""
		for act in acts {
			if act.kind == .Invert_If_Statement {
				inv_out = intel.apply_text_edits(inv_src, act.edits, context.temp_allocator)
				break
			}
		}
		testing.expectf(t, strings.contains(inv_out, "lbl: if (!(a) || !(b)) && !(c)"),
			"Invert if must preserve label & De Morgan parens (got:\n%s)", inv_out)

		cv: cc.Canvas
		cc.canvas_init(&cv, "a\nb")
		defer cc.canvas_destroy(&cv)
		_ = cc.canvas_replace_all_text(&cv, "a\r\nb")
		testing.expectf(t, cc.canvas_text(&cv) == "a\nb",
			"CRLF canvas_replace_all_text must not double newlines (got %q)", cc.canvas_text(&cv))

		org_src := "package p\nimport \"core:strings\"\n// Math helpers\nimport \"core:fmt\"\nmain :: proc() { _ = fmt.tprintf; _ = strings.trim_space }\n"
		doc_org: intel.Document
		testing.expect(t, intel.document_init(&doc_org, "org.odin", context.allocator), "doc_org init")
		defer intel.document_destroy(&doc_org, context.allocator)
		_ = intel.document_update(&doc_org, org_src, 1)
		if org_act, ok_o := intel.plan_organize_imports(&doc_org, nil, context.temp_allocator); ok_o {
			org_out := intel.apply_text_edits(org_src, org_act.edits, context.temp_allocator)
			testing.expectf(t, strings.contains(org_out, "// Math helpers"),
				"plan_organize_imports must preserve standalone inter-import comments (got:\n%s)", org_out)
		}

		ext_src := "package p\nf :: proc() {\n\tMAX :: 10\n\tx := MAX + 1\n\t_ = x\n}\n"
		doc_ext: intel.Document
		testing.expect(t, intel.document_init(&doc_ext, "ext.odin", context.allocator), "doc_ext init")
		defer intel.document_destroy(&doc_ext, context.allocator)
		_ = intel.document_update(&doc_ext, ext_src, 1)
		sel_s := strings.index(ext_src, "x := MAX + 1")
		sel_e := sel_s + len("x := MAX + 1")
		_, ext_ok := intel.plan_extract_procedure(&doc_ext, nil, nil, sel_s, sel_e, "helper", context.temp_allocator)
		testing.expect(t, !ext_ok, "plan_extract_procedure must refuse capturing local constant `MAX :: 10` as runtime param")
	}

	// C. Domain 2: For_Loop labeled break out of Switch, cross-scope loop output hoist, typed Float
	//    defaults, Delay_Timer in Event_Tick & prefixed Event_Init, Vec3->[3]u8 color, EQS sub_op,
	//    Bodin Return_Stmt state wiring & mixed alias guard, MaterialUBO single-line/named + epsilon.
	{
		g: engine.Visual_Graph
		g.name = strings.clone("iter19_bp")
		defer engine.vg_destroy_graph(&g)
		engine.vg_ensure_default_spaces(&g)
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("hit_p"), pin_type = .Vec3})
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("ratio"), pin_type = .Float})

		ev_tick := engine.vg_add_node(&g, .Event_Tick, {0, 0})
		ev_init := engine.vg_add_node(&g, .Event_Init, {0, 400})
		fl := engine.vg_add_node(&g, .For_Loop, {180, 0})
		sw := engine.vg_add_node(&g, .Switch_Value, {360, 0})
		brk := engine.vg_add_node(&g, .Break_Loop, {540, 0})
		ray := engine.vg_add_node(&g, .Physics_Raycast, {360, 120})
		set_hp := engine.vg_add_node(&g, .Set_Variable, {540, 200}, "hit_p")
		div_n := engine.vg_add_node(&g, .Math_Float, {180, 260})
		if dn := engine.vg_find_node(&g, div_n); dn != nil {
			dn.math_op = .Div
			if len(dn.inputs) >= 2 {
				dn.inputs[0].default_f32 = 1.0
				dn.inputs[1].default_f32 = 2.0
			}
		}
		set_r := engine.vg_add_node(&g, .Set_Variable, {700, 200}, "ratio")
		dl_tick := engine.vg_add_node(&g, .Delay_Timer, {860, 200})
		dl_init := engine.vg_add_node(&g, .Delay_Timer, {180, 400})
		pr_done := engine.vg_add_node(&g, .Print_String, {380, 400})
		mk_v3 := engine.vg_add_node(&g, .Make_Vec3, {180, 520})
		eqs_n := engine.vg_add_node(&g, .EQS_Run_Query, {580, 400})
		if en := engine.vg_find_node(&g, eqs_n); en != nil {
			en.sub_op = engine.vg_eqs_pack_sub_op(.Air3D_Grid, .All_Sorted, true, true, false)
		}
		// Tick -> For_Loop -> Body(Ray -> Switch -> Case 0 -> Break_Loop), Completed -> Set hit_p -> Set ratio -> Delay_Timer(tick)
		append(&g.wires,
			engine.VG_Wire{from_uid = ev_tick, from_pin = 0, to_uid = fl, to_pin = 0},
			engine.VG_Wire{from_uid = fl, from_pin = 0, to_uid = ray, to_pin = 0},
			engine.VG_Wire{from_uid = ray, from_pin = 0, to_uid = sw, to_pin = 0},
			engine.VG_Wire{from_uid = sw, from_pin = 0, to_uid = brk, to_pin = 0},
			engine.VG_Wire{from_uid = fl, from_pin = 2, to_uid = set_hp, to_pin = 0},
			engine.VG_Wire{from_uid = ray, from_pin = 2, to_uid = set_hp, to_pin = 1},
			engine.VG_Wire{from_uid = set_hp, from_pin = 0, to_uid = set_r, to_pin = 0},
			engine.VG_Wire{from_uid = div_n, from_pin = 0, to_uid = set_r, to_pin = 1},
			engine.VG_Wire{from_uid = set_r, from_pin = 0, to_uid = dl_tick, to_pin = 0},
			engine.VG_Wire{from_uid = ev_init, from_pin = 0, to_uid = dl_init, to_pin = 0},
			engine.VG_Wire{from_uid = dl_init, from_pin = 1, to_uid = pr_done, to_pin = 0},
			engine.VG_Wire{from_uid = mk_v3, from_pin = 0, to_uid = pr_done, to_pin = 5},
			engine.VG_Wire{from_uid = pr_done, from_pin = 0, to_uid = eqs_n, to_pin = 0},
		)
		em := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "iter19_pkg", "pref")
		testing.expectf(t, strings.contains(em, "loop_") && strings.contains(em, "break loop_"),
			"Break_Loop inside Switch_Value must emit labeled loop break:\n%s", em)
		testing.expectf(t, strings.contains(em, "res_") && strings.contains(em, ": [3]f32\n"),
			"For_Loop body output consumed after Completed must be predeclared before loop:\n%s", em)
		testing.expectf(t, strings.contains(em, "f32(1)") && strings.contains(em, "f32(2)"),
			"Unwired Float defaults must emit typed f32(...) literals:\n%s", em)
		testing.expectf(t, strings.contains(em, "hot.timer_step("),
			"Delay_Timer in Event_Tick must emit hot.timer_step:\n%s", em)
		testing.expectf(t, strings.contains(em, "pref_after_delay_"),
			"Delay_Timer in Event_Init with sym_prefix must qualify continuation proc:\n%s", em)
		testing.expectf(t, strings.contains(em, "hot.vec3_to_rgb_u8("),
			"Vec3 wired into [3]u8 Print_String.Color must emit hot.vec3_to_rgb_u8:\n%s", em)
		testing.expectf(t, strings.contains(em, ".Air3D_Grid") && strings.contains(em, ".Wall_Clearance_3D") && strings.contains(em, ".Physics_Line_Of_Sight"),
			"EQS_Run_Query must emit unpacked generator/scorers:\n%s", em)

		// Bodin lifter: Return_Stmt `st.speed * 2.0` + mixed `st.limit > limit` alias guard.
		src_lift := `package lift19
State :: struct { speed: f32, limit: f32 }
@(bp_tunnel)
calc :: proc(st: ^State, speed: f32) -> f32 {
	return st.speed * 2.0
}
@(bp_tunnel)
check :: proc(st: ^State, limit: f32) -> bool {
	if st.limit > limit {
		return true
	}
	return false
}
`
		g_lift: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_lift)
		_, ok_l := engine.vg_lift_odin_source_to_graph(&g_lift, src_lift, "lift19")
		testing.expect(t, ok_l, "lift19 must lift cleanly")
		em_lift := vs.transpile_graph_to_clean_v2_odin(&g_lift, "", context.temp_allocator, "lift19")
		testing.expectf(t, strings.contains(em_lift, "st.speed") && strings.contains(em_lift, "st.limit > limit"),
			"Lifter must keep st.speed in Return_Stmt and not alias st.limit > limit:\n%s", em_lift)

		// Material Studio V2: single-line named `MaterialUBO { ... } ubo;` and small float epsilon.
		sh_src := `#version 450
#include "mat_lib/haati_surface.glsl"
layout(set = 3, binding = 1) uniform MaterialUBO { float eps; vec4 tint; } ubo;
void surface_eval(in HaatiSurfaceInput inp, out HaatiSurfaceOutput o) {
	float d = 1.0 / (inp.uv.x + 0.00001 + ubo.eps);
	o.albedo = ubo.tint.rgb * d;
	o.roughness = 0.5;
	o.metallic = 0.0;
	o.emissive = vec3(0.0);
	o.alpha = 1.0;
	o.normal_ts = vec3(0.0, 0.0, 1.0);
}
`
		cat19: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat19)
		mat_studio.glsl_catalog_refresh(&cat19, "assets/shaders/lib", context.allocator)
		mg, ok_mg, _, _ := mat_studio.mat_v2_lift_glsl_to_graph(sh_src, &cat19, "test19", context.allocator)
		defer mat_studio.mat_graph_v2_destroy(&mg)
		testing.expect(t, ok_mg, "single-line named MaterialUBO shader must lift")
		em_sh, ok_em, _ := mat_studio.mat_v2_emit_glsl(&mg, &cat19, context.temp_allocator)
		testing.expectf(t, ok_em && strings.contains(em_sh, "haati_ubo.tint") && strings.contains(em_sh, "haati_ubo.eps") && strings.count(em_sh, "haati_ubo.tint") == strings.count(em_sh, "ubo.tint"),
			"Named single-line MaterialUBO must lift fields and normalize ubo.* -> haati_ubo.*:\n%s", em_sh)
		testing.expectf(t, strings.contains(em_sh, "1e-05") || strings.contains(em_sh, "0.00001"),
			"Small float epsilon 1e-5 must not round to 0.0:\n%s", em_sh)
	}

	// D. Domain 1: Authoritative brickmap body cleanup & slider motor sign + sleeping wake.
	{
		sw := sdf.sdf_world_create()
		defer sdf.sdf_world_destroy(sw)
		sw.config.gravity = {0, 0, 0}
		sw.config.use_multithreading = false

		// 1. Brickmap authoritative removal safety net
		cube_pts := [8][3]f32{
			{-0.5, -0.5, -0.5}, { 0.5, -0.5, -0.5}, { 0.5,  0.5, -0.5}, {-0.5,  0.5, -0.5},
			{-0.5, -0.5,  0.5}, { 0.5, -0.5,  0.5}, { 0.5,  0.5,  0.5}, {-0.5,  0.5,  0.5},
		}
		cube_inds := [36]u32{
			0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7,
			0, 1, 5, 0, 5, 4, 2, 3, 7, 2, 7, 6,
			0, 4, 7, 0, 7, 3, 1, 2, 6, 1, 6, 5,
		}
		bm := sdf.sdf_bake_mesh_brickmap(cube_pts[:], cube_inds[:], 8, 2.0, true)
		testing.expect(t, bm != nil, "brickmap created")
		if bm != nil {
			defer sdf.sdf_brickmap_destroy(bm)
			b_m := sdf.sdf_add_mesh_sdf(sw, bm, false, {0, 0, 0}, body_type = .Static)
			b_f := sdf.sdf_add_faker_mesh(sw, bm, {}, {5, 0, 0}, 1, {}, {1, 1, 1}, 1, .Static)
			rem_n := sdf.sdf_world_remove_bodies_referencing_brickmap(sw, bm)
			testing.expectf(t, rem_n == 2 && !sdf.sdf_body_is_valid(sw, b_m) && !sdf.sdf_body_is_valid(sw, b_f),
				"sdf_world_remove_bodies_referencing_brickmap must purge both .Mesh_SDF and .Faker_Mesh (removed=%d)", rem_n)
		}

		// 2. Slider motor sign (+ax_w) + waking a sleeping jointed body
		anc := sdf.sdf_add_box(sw, {0, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Static)
		sld := sdf.sdf_add_sphere(sw, {0, 2, 0}, 0.25, .Dynamic)
		sj := sdf.sdf_add_slider_joint(sw, anc, sld, {0, 2, 0}, {0, 0, 0}, {1, 0, 0}, {1, 0, 0}, -1.0, 5.0, true)
		sw.bodies[sld].sleeping = true
		sw.joints[sj].use_motor = true
		sw.joints[sj].motor_target_vel = 3.0
		sw.joints[sj].motor_max_force = 80.0
		for _ in 0 ..< 25 {
			sdf.sdf_world_step(sw, 1.0 / 60.0)
			free_all(context.temp_allocator)
		}
		testing.expectf(t, !sw.bodies[sld].sleeping && sw.bodies[sld].pos.x > 0.35,
			"Positive slider motor must wake sleeping body and drive it in +ax_w (pos.x=%f sleeping=%v)",
			sw.bodies[sld].pos.x, sw.bodies[sld].sleeping)
	}
}

@(test)
test_v01_iter20_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 1: XPBD/CCD waking sleeping bodies safely, Hinge/Slider viscous spring damping,
	//    .fmesh v5 round-trip (mesh_local_id, cut_material_guid, wrap_mode_used, analytic_prims, 0.40 margin),
	//    and CSG_Convex.indestructible preservation across csg_volume_bake_changes.
	{
		// 1. CCD fast body waking a sleeping neighbor + Hinge/Slider viscous damping stability
		sw := sdf.sdf_world_create()
		defer sdf.sdf_world_destroy(sw)
		sw.config.gravity = {0, 0, 0}
		sw.config.use_multithreading = false

		// Wake sleeping bodies during CCD + joint solve while `_active_dyn_ids` grows/reallocates
		fast_b := sdf.sdf_add_sphere(sw, {-3, 0, 0}, 0.25, .Dynamic)
		sw.bodies[fast_b].vel = {40, 0, 0}
		sleepers: [12]u32
		for i in 0 ..< len(sleepers) {
			b := sdf.sdf_add_sphere(sw, {f32(i) * 0.6, 0, 0}, 0.25, .Dynamic)
			sw.bodies[b].sleeping = true
			sleepers[i] = b
		}
		// Hinge with viscous angular damping + Slider with viscous linear damping
		anc_h := sdf.sdf_add_box(sw, {0, 10, 0}, {0.5, 0.5, 0.5}, body_type = .Static)
		arm_h := sdf.sdf_add_box(sw, {0, 10, 0}, {0.2, 0.5, 0.2}, body_type = .Dynamic)
		hj := sdf.sdf_add_hinge_joint(sw, anc_h, arm_h, {0, 10, 0}, {0, 0, 0}, {0, 0, 1}, {0, 0, 1})
		sw.joints[hj].use_spring = true
		sw.joints[hj].spring_stiffness = 20.0
		sw.joints[hj].spring_damping = 4.0
		sw.bodies[arm_h].ang_vel = {0, 0, 6.0}

		anc_s := sdf.sdf_add_box(sw, {0, 20, 0}, {0.5, 0.5, 0.5}, body_type = .Static)
		car_s := sdf.sdf_add_sphere(sw, {0.5, 20, 0}, 0.25, .Dynamic)
		sj := sdf.sdf_add_slider_joint(sw, anc_s, car_s, {0, 20, 0}, {0, 0, 0}, {1, 0, 0}, {1, 0, 0}, -2.0, 2.0, true)
		sw.joints[sj].use_spring = true
		sw.joints[sj].spring_stiffness = 25.0
		sw.joints[sj].spring_damping = 5.0
		sw.bodies[car_s].vel = {4.0, 0, 0}

		for _ in 0 ..< 45 {
			sdf.sdf_world_step(sw, 1.0 / 60.0)
			free_all(context.temp_allocator)
		}
		testing.expectf(t, abs(sw.bodies[arm_h].ang_vel.z) < 2.5,
			"Hinge viscous angular damping must damp angular velocity smoothly (got %f)", sw.bodies[arm_h].ang_vel.z)
		testing.expectf(t, abs(sw.bodies[car_s].vel.x) < 1.5,
			"Slider viscous linear damping must damp spring velocity smoothly (got %f)", sw.bodies[car_s].vel.x)

		// 2. CSG_Convex.indestructible preservation across csg_volume_bake_changes
		vol: cad_csg.CSGVolume
		cad_csg.reset_CSGVolume(&vol)
		defer cad_csg.cleanup_CSGVolume(&vol)
		_ = cad_csg.csg_volume_add_brush(&vol, "IndestCore", .Add, .Box, {0, 0, 0}, {1, 1, 1}, 0, {180, 180, 180, 255}, false, false)
		_ = cad_csg.csg_volume_add_brush(&vol, "DestShell", .Add, .Box, {1.2, 0, 0}, {1, 1, 1}, 0, {200, 160, 120, 255}, true, false)
		cad_csg.csg_volume_rebuild(&vol)
		cad_csg.csg_volume_bake_changes(&vol)
		cad_csg.csg_volume_rebuild(&vol)
		ind_cnt, dest_cnt := 0, 0
		for _, ch in vol.chunks {
			ind_cnt += len(ch.indestructible_hulls)
			dest_cnt += len(ch.destructible_hulls)
		}
		testing.expectf(t, ind_cnt > 0 && dest_cnt > 0,
			"csg_volume_bake_changes must preserve indestructible vs destructible hulls separately (ind=%d dest=%d)", ind_cnt, dest_cnt)

		// 3. .fmesh v5 round-trip (margin 0.40, mesh_local_id, cut_material_guid, wrap_mode_used, analytic_prims)
		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}
		fvol: cad_csg.CSGVolume
		cad_csg.reset_CSGVolume(&fvol)
		defer cad_csg.cleanup_CSGVolume(&fvol)
		fvol.kind = .Faker_Mesh
		ff := cad_csg.csg_ensure_faker(&fvol)
		ff.mesh_guid = engine.Asset_GUID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
		ff.mesh_local_id = 77
		fvol.faker_cut_material_guid = engine.Asset_GUID{16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1}
		ff.margin = 0.40
		fvol.wrap_mode_used = .Analytic_Primitive_Fit
		append(&fvol.analytic_prims, cad_csg.CSG_Analytic_Prim{kind = .Box, local_pos = {0, 0.5, 0}, local_rot = {0, 0, 0, 1}, half_extents = {0.5, 0.5, 0.5}})
		_ = cad_csg.csg_volume_add_brush(&fvol, "FakerHull", .Add, .Box, {0, 0, 0}, {1, 1, 1}, 0, {255, 255, 255, 255}, false, true)
		cad_csg.csg_volume_rebuild(&fvol)
		fmesh_rel := "builds/_iter20_test_v5.fmesh"
		defer os.remove(fmesh_rel)
		testing.expect(t, cad_csg.csg_save_faker_mesh_binary(&fvol, fmesh_rel), "save .fmesh v5")
		sp_h := cad_csg.csg_spawn_faker_mesh_from_binary({0, 1, 0}, fmesh_rel)
		testing.expect(t, sp_h != {}, "spawn .fmesh v5")
		if sp_h != {} {
			_, sp_v := engine.transform_get_comp(sp_h, cad_csg.CSGVolume)
			testing.expect(t, sp_v != nil, "spawned .fmesh must have CSGVolume")
			if sp_v != nil {
				testing.expect_value(t, cad_csg.csg_faker_mesh_local_id(sp_v), engine.Local_ID(77))
				testing.expect(t, sp_v.faker_cut_material_guid == fvol.faker_cut_material_guid, ".fmesh v5 must restore faker_cut_material_guid")
				testing.expect_value(t, sp_v.wrap_mode_used, cad_csg.CSG_Mesh_Wrap_Mode.Analytic_Primitive_Fit)
				testing.expect_value(t, len(sp_v.analytic_prims), 1)
				testing.expectf(t, abs(cad_csg.csg_faker_margin(sp_v) - 0.40) < 1e-4, ".fmesh v5 must preserve 0.40 margin (got %f)", cad_csg.csg_faker_margin(sp_v))
			}
		}
	}

	// B. Domain 4: Writable jail root self-ref & engine source protection, hot_async_dispatch deadlock safety,
	//    asset_db re-init cleanup.
	{
		eng_root := engine.engine_root()
		testing.expect(t, !engine.path_is_writable_within_root(eng_root, eng_root, false),
			"path_is_writable_within_root must reject root directory self-reference")
		root_dotdot, _ := filepath.join({eng_root, "assets", ".."}, context.temp_allocator)
		testing.expect(t, !engine.path_is_writable_within_root(root_dotdot, eng_root, false),
			"path_is_writable_within_root must reject assets/.. root self-reference")
		if !engine.has_active_project() {
			testing.expect(t, engine.path_is_writable_in_active_project("haati/engine/project_root.odin"),
				"path_is_writable_in_active_project must keep haati/engine scripts unlocked for user editing")
			testing.expect(t, engine.path_is_writable_in_active_project("core_components/cad_csg/csg_math.odin"),
				"path_is_writable_in_active_project must keep core_components scripts unlocked for user editing")
			when ODIN_OS == .Windows {
				testing.expect(t, !engine.path_is_writable_in_active_project("C:/Windows/Temp/haati_escape_probe.txt"),
					"path_is_writable_in_active_project must reject external host paths outside Engine/Project roots")
			}
			testing.expect(t, engine.path_is_writable_in_active_project("builds/iter20_writable_probe.txt"),
				"path_is_writable_in_active_project must allow builds/ inside engine root")
		}

		// hot_async_dispatch with pre-counted fence & done_event_tag must complete cleanly without deadlocking
		ran_flag: i32 = 0
		worker :: proc "cdecl" (ud: rawptr) {
			if ud != nil do (cast(^i32)ud)^ = 1
		}
		engine.hot_async_dispatch({}, &ran_flag, worker, "iter20.async.done")
		engine.hot_async_exiting_play_mode()
		testing.expect_value(t, ran_flag, i32(1))
	}

	// C. Domain 3: ASCII byte-length-preserving tolower on Ⱥ/K, organize imports trailing code guard,
	//    formatter `for init; ;`, `#align`, `Slice_Expr` comments, `using`, commented import group;
	//    invert-if `lbl: if` / `else do` / single-branch; extract-proc guards; overtype no-op undo.
	{
		tricky := "ȺK_Alpha"
		low := core.ascii_to_lower(tricky, context.temp_allocator)
		testing.expectf(t, len(low) == len(tricky) && strings.has_suffix(low, "_alpha"),
			"core.ascii_to_lower must preserve exact UTF-8 byte length (in=%d out=%d)", len(tricky), len(low))

		org_trail := "package p\nimport \"core:fmt\"; X :: 123\nimport \"core:os\"\n"
		doc_ot: intel.Document
		testing.expect(t, intel.document_init(&doc_ot, "ot.odin", context.allocator), "doc_ot init")
		defer intel.document_destroy(&doc_ot, context.allocator)
		_ = intel.document_update(&doc_ot, org_trail, 1)
		_, ok_ot := intel.plan_organize_imports(&doc_ot, nil, context.temp_allocator)
		testing.expect(t, !ok_ot, "plan_organize_imports must abort when an import line has trailing `; X :: 123`")

		fmt_src := "package p\n// comment keeps group order\nimport \"core:os\"\nimport \"core:fmt\"\nusing fmt\nU :: union #align 16 { int, f32 }\nS :: struct #max_field_align 8 { x: int }\nf :: proc(a: []int) {\n\tfor i := 0; ; {\n\t\tif i > 0 do break\n\t\ti += 1\n\t}\n\t_ = a[0 : /*keep*/ 1]\n}\n"
		fmted, ok_fmt := odin_fmt.format_odin_source(fmt_src, allocator = context.temp_allocator)
		testing.expect(t, ok_fmt, "formatter must succeed")
		testing.expectf(t, strings.contains(fmted, "for i := 0;;") || strings.contains(fmted, "for i := 0; ;"), "formatter must preserve `for init; ;` (got:\n%s)", fmted)
		testing.expectf(t, strings.contains(fmted, "union #align 16"), "formatter must preserve `union #align 16` (got:\n%s)", fmted)
		testing.expectf(t, strings.contains(fmted, "struct #max_field_align 8"), "formatter must preserve `#max_field_align 8` (got:\n%s)", fmted)
		testing.expectf(t, strings.contains(fmted, "using fmt"), "formatter must preserve top-level `using` (got:\n%s)", fmted)
		testing.expectf(t, strings.contains(fmted, "/*keep*/"), "formatter must preserve comment inside Slice_Expr (got:\n%s)", fmted)
		testing.expectf(t, strings.index(fmted, "\"core:os\"") < strings.index(fmted, "\"core:fmt\""),
			"formatter must not scramble commented import groups (got:\n%s)", fmted)

		inv_src := "package p\nf :: proc(a: bool) {\n\tlbl: if a {\n\t\t_ = 1\n\t} else do _ = 2\n}\n"
		doc_inv: intel.Document
		testing.expect(t, intel.document_init(&doc_inv, "inv.odin", context.allocator), "doc_inv init")
		defer intel.document_destroy(&doc_inv, context.allocator)
		_ = intel.document_update(&doc_inv, inv_src, 1)
		acts_inv := intel.get_code_actions(&doc_inv, nil, nil, strings.index(inv_src, "if a"), -1, -1, context.temp_allocator)
		inv_found := false
		for a in acts_inv {
			if strings.contains(a.title, "Invert") {
				inv_found = true
				res_inv := intel.apply_text_edits(inv_src, a.edits, context.temp_allocator)
				testing.expectf(t, strings.count(res_inv, "lbl:") == 1 && !strings.contains(res_inv, "else do _ ="),
					"invert-if must not duplicate label and must normalize `else do` (got:\n%s)", res_inv)
			}
		}
		testing.expect(t, inv_found, "Invert if action must be offered on labeled if/else-do")

		ext_ret_src := "package p\nf :: proc() -> int {\n\tx := 1\n\treturn x\n}\n"
		doc_er: intel.Document
		testing.expect(t, intel.document_init(&doc_er, "er.odin", context.allocator), "doc_er init")
		defer intel.document_destroy(&doc_er, context.allocator)
		_ = intel.document_update(&doc_er, ext_ret_src, 1)
		rs_i := strings.index(ext_ret_src, "x := 1")
		re_i := strings.index(ext_ret_src, "return x") + len("return x")
		_, ok_er := intel.plan_extract_procedure(&doc_er, nil, nil, rs_i, re_i, "bad_ret", context.temp_allocator)
		testing.expect(t, !ok_er, "plan_extract_procedure must reject selection containing Return_Stmt")

		// Closing-char overtype skip must return false and NOT push an empty undo step
		canv: cc.Canvas
		cc.canvas_init(&canv, ")abc")
		defer cc.canvas_destroy(&canv)
		canv.auto_close_pairs = true
		canv.cursors[0] = cc.Cursor{pos = 0, anchor = 0}
		undo_before := len(canv.pt.undo_stack)
		mutated := cc.canvas_insert_text(&canv, ")", 1.0, true)
		testing.expect(t, !mutated && len(canv.pt.undo_stack) == undo_before && canv.cursors[0].pos == 1,
			"overtyping closing pair char must return false, advance cursor, and push zero undo entries")
	}

	// D. Domain 2: Null Hot_Entity guard, Set_Variable.Out transpiler, cross-width Quick-Bind i32->f32,
	//    Math_Expr float `%` & linalg.* & VM asin/acos/atan, Make_Struct bound_expr, non-contiguous enum parity.
	{
		testing.expect(t, engine.hot_entity_to_transform({}) == {},
			"zero Hot_Entity{} must return null Transform_Handle{}")

		g: engine.Visual_Graph
		g.name = strings.clone("iter20_bp")
		defer engine.vg_destroy_graph(&g)
		engine.vg_ensure_default_spaces(&g)
		ed := engine.VG_Enum_Decl{
			name           = strings.clone("ArmorTier"),
			backing_type   = strings.clone("u8"),
			variants       = make([dynamic]string),
			variant_values = make([dynamic]string),
		}
		append(&ed.variants, strings.clone("Light"), strings.clone("Heavy"))
		append(&ed.variant_values, strings.clone("10"), strings.clone("20"))
		append(&g.enums, ed)
		sd := engine.VG_Struct_Decl{name = strings.clone("Pair"), fields = make([dynamic]engine.VG_Struct_Field)}
		append(&sd.fields, engine.VG_Struct_Field{name = strings.clone("x"), pin_type = .Float})
		append(&g.structs, sd)
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("iv"), pin_type = .Int, default_int = 7})
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("fv"), pin_type = .Float})
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("mv"), pin_type = .Float})
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("pv"), pin_type = .Struct_Val, custom_type_name = strings.clone("Pair")})
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("tier"), pin_type = .Enum_U8, custom_type_name = strings.clone("ArmorTier"), default_u64 = 20})

		ev := engine.vg_add_node(&g, .Event_Init, {0, 0})
		set_fv := engine.vg_add_node(&g, .Set_Variable, {180, 0}, "fv")
		if sn := engine.vg_find_node(&g, set_fv); sn != nil && len(sn.inputs) > 1 {
			sn.inputs[1].bound_expr = strings.clone("st.iv")
		}
		set_mv := engine.vg_add_node(&g, .Set_Variable, {360, 0}, "mv")
		me := engine.vg_add_node(&g, .Math_Expr, {180, 120})
		if mn := engine.vg_find_node(&g, me); mn != nil {
			if mn.math_expr != "" do delete(mn.math_expr)
			mn.math_expr = strings.clone("asin(0.5) + acos(0.5) + atan(1.0) + (5.5 % 2.0)")
		}
		mk_s := engine.vg_add_node(&g, .Make_Struct, {360, 140}, "Pair")
		if ms := engine.vg_find_node(&g, mk_s); ms != nil && len(ms.inputs) > 0 {
			ms.inputs[0].bound_expr = strings.clone("st.iv")
		}
		set_pv := engine.vg_add_node(&g, .Set_Variable, {540, 0}, "pv")
		set_tr := engine.vg_add_node(&g, .Set_Variable, {630, 0}, "tier")
		if stn := engine.vg_find_node(&g, set_tr); stn != nil && len(stn.inputs) > 1 {
			stn.inputs[1].default_u64 = 20
		}
		// Wire Event_Init -> set_fv -> set_mv -> set_pv -> set_tr -> pr; also consume set_fv.Out (pin 1) into Print_String!
		pr := engine.vg_add_node(&g, .Print_String, {720, 0})
		append(&g.wires,
			engine.VG_Wire{from_uid = ev, from_pin = 0, to_uid = set_fv, to_pin = 0},
			engine.VG_Wire{from_uid = set_fv, from_pin = 0, to_uid = set_mv, to_pin = 0},
			engine.VG_Wire{from_uid = me, from_pin = 0, to_uid = set_mv, to_pin = 1},
			engine.VG_Wire{from_uid = set_mv, from_pin = 0, to_uid = set_pv, to_pin = 0},
			engine.VG_Wire{from_uid = mk_s, from_pin = 0, to_uid = set_pv, to_pin = 1},
			engine.VG_Wire{from_uid = set_pv, from_pin = 0, to_uid = set_tr, to_pin = 0},
			engine.VG_Wire{from_uid = set_tr, from_pin = 0, to_uid = pr, to_pin = 0},
			engine.VG_Wire{from_uid = set_fv, from_pin = 1, to_uid = pr, to_pin = 1},
		)

		// 1. Live eval + VM execution parity (cross-width bound_expr i32->f32, asin/acos/atan + %, non-contiguous enum=20)
		bb_ev: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb_ev)
		engine.vg_eval_event_live(&g, &bb_ev, {}, 1.0 / 60.0, .Event_Init)
		expected_mv := f32(math.asin(f64(0.5)) + math.acos(f64(0.5)) + math.atan(f64(1.0)) + 1.5)
		testing.expectf(t, abs(bb_ev.slots[1].val_f32 - 7.0) < 1e-4,
			"Eval cross-width bound_expr i32->f32 must yield 7.0 (got %f)", bb_ev.slots[1].val_f32)
		testing.expectf(t, abs(bb_ev.slots[2].val_f32 - expected_mv) < 1e-3,
			"Eval Math_Expr asin+acos+atan+mod mismatch (got %f want %f)", bb_ev.slots[2].val_f32, expected_mv)
		testing.expect_value(t, bb_ev.slots[4].val_u64, u64(20))

		bb_vm: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb_vm)
		engine.vg_sync_blackboard(&g, &bb_vm)
		testing.expect(t, engine.vg_vm_run_entry(&g, &bb_vm, {}, 1.0 / 60.0, ev), "vg_vm_run_entry must succeed")
		testing.expectf(t, abs(bb_vm.slots[1].val_f32 - 7.0) < 1e-4,
			"VM cross-width bound_expr i32->f32 must yield 7.0 (got %f)", bb_vm.slots[1].val_f32)
		testing.expectf(t, abs(bb_vm.slots[2].val_f32 - expected_mv) < 1e-3,
			"VM Math_Expr asin+acos+atan+mod mismatch (got %f want %f)", bb_vm.slots[2].val_f32, expected_mv)
		testing.expect_value(t, bb_vm.slots[4].val_u64, u64(20))

		// 2. Transpiler checks: Set_Variable.Out `res_`, cross-width `f32(st.iv)`, `math.mod(`, `Make_Struct` bound_expr, enum `.Heavy`
		em := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "iter20_bp")
		testing.expectf(t, strings.contains(em, "res_") && strings.contains(em, "= st.fv"),
			"Set_Variable with wired Out pin must bind res_<uid>_1 = st.<var>:\n%s", em)
		testing.expectf(t, strings.contains(em, "f32(st.iv)"),
			"Cross-width Quick-Bind i32->f32 must emit f32(st.iv):\n%s", em)
		testing.expectf(t, strings.contains(em, "math.mod(") && strings.contains(em, "math.asin("),
			"Math_Expr must rewrite float %% -> math.mod(...) and qualify math.asin:\n%s", em)
		testing.expectf(t, strings.contains(em, "Pair{x = f32(st.iv)}"),
			"Make_Struct must honor bound_expr with autocast:\n%s", em)
		testing.expectf(t, strings.contains(em, "ArmorTier.Heavy"),
			"Non-contiguous enum default_u64=20 must emit ArmorTier.Heavy:\n%s", em)
	}
}

@(test)
test_v01_iter21_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 1: XPBD CCD restitution + channel matrix filter, ControlRig nil eye-level guards,
	//    and CSG_Convex.indestructible preservation across csg_clean_and_simplify_hulls.
	{
		sw := sdf.sdf_world_create()
		defer sdf.sdf_world_destroy(sw)
		sw.config.gravity = {0, 0, 0}
		sw.config.use_multithreading = false
		sw.config.use_linearized_solver = false

		// Static wall at x = 2.0 (x in [2.0, 3.0]); fast CCD sphere (r=0.25) at x=0.5 moving +X at 200 m/s
		// (3.33m displacement in 1/60s — would tunnel completely through the 1.0m wall without CCD)
		wall := sdf.sdf_add_box(sw, {2.5, 0, 0}, {0.5, 2.0, 2.0}, body_type = .Static)
		sw.bodies[wall].restitution = 0.8
		proj := sdf.sdf_add_sphere(sw, {0.5, 0, 0}, 0.25, .Dynamic)
		sw.bodies[proj].continuous_cd = true
		sw.bodies[proj].restitution = 0.8
		sw.bodies[proj].vel = {200.0, 0, 0}
		sdf.sdf_world_step(sw, 1.0 / 60.0)
		testing.expectf(t, sw.bodies[proj].pos.x < 2.0 && sw.bodies[proj].vel.x < -50.0,
			"XPBD CCD TOI clamp & restitution impulse must survive _derive_vel_worker (got pos.x=%f vel.x=%f)",
			sw.bodies[proj].pos.x, sw.bodies[proj].vel.x)

		// ControlRig nil eye-level guards must never crash
		p_nil := crig.control_rig_get_eye_level_world_position(nil)
		tp_nil, tr_nil := crig.control_rig_get_eye_level_world_transform(nil)
		testing.expect(t, p_nil == {} && tp_nil == {} && tr_nil != 0,
			"control_rig_get_eye_level_world_* must safely handle nil rig")

		// csg_clean_and_simplify_hulls must preserve indestructible flag and never weld across destructible boundary
		hulls := make([dynamic]cad_csg.CSG_Convex, 0, 3)
		defer {
			for &h in hulls do cad_csg.convex_destroy(&h)
			delete(hulls)
		}
		h0, ok0 := cad_csg.csg_make_primitive_convex(.Box, {0, 0, 0}, {1, 1, 1}, 0, {255, 255, 255, 255}, 0.5, 0, true, 1)
		h1, ok1 := cad_csg.csg_make_primitive_convex(.Box, {1, 0, 0}, {1, 1, 1}, 0, {255, 255, 255, 255}, 0.5, 0, true, 2)
		h2, ok2 := cad_csg.csg_make_primitive_convex(.Box, {2, 0, 0}, {1, 1, 1}, 0, {255, 255, 255, 255}, 0.5, 0, true, 3)
		testing.expect(t, ok0 && ok1 && ok2, "create test hulls")
		h0.indestructible = true
		h1.indestructible = true
		h2.indestructible = false
		append(&hulls, h0, h1, h2)
		_ = cad_csg.csg_clean_and_simplify_hulls(&hulls)
		ind_n, dest_n := 0, 0
		for h in hulls {
			if h.indestructible do ind_n += 1
			else do dest_n += 1
		}
		testing.expectf(t, ind_n == 1 && dest_n == 1,
			"csg_clean_and_simplify_hulls must merge h0+h1 keeping indestructible=true without absorbing h2 (ind=%d dest=%d)", ind_n, dest_n)
	}

	// B. Domain 4: External OS host paths outside Engine & Project roots remain blocked on save.
	{
		when ODIN_OS == .Windows {
			testing.expect(t, !engine.path_is_writable_in_active_project("C:/Windows/Temp/haati_iter21_probe.odin"),
				"external OS path outside Engine/Project roots must remain blocked")
			testing.expect(t, !engine.material_save_to_file("C:/Windows/Temp/haati_iter21_escape.mat", {}),
				"material_save_to_file must reject external OS host path")
			testing.expect(t, !engine.scene_save_empty_to_file("Escape", "C:/Windows/Temp/haati_iter21_escape.scene"),
				"scene_save_empty_to_file must reject external OS host path")
		}
	}

	// C. Domain 3: Formatter (`using import`, stacked state flags, `#const`, `#soa_split`),
	//    organize imports `using import`, invert-if `do done()`, `#subtype` pack pin,
	//    escaped quote overtype & `Shift+Tab` no-op undo invariant.
	{
		fmt_src := "package p\nusing import \"core:fmt\"\nS :: struct {\n\t#soa_split a: [4]f32,\n}\nf :: proc(#const x: int) {\n\t#no_bounds_check #no_type_assert {\n\t\t_ = x\n\t}\n}\n"
		fmted, ok_f := odin_fmt.format_odin_source(fmt_src, allocator = context.temp_allocator)
		testing.expect(t, ok_f, "iter21 formatter must succeed")
		testing.expectf(t, strings.contains(fmted, "using import \"core:fmt\"") &&
			strings.contains(fmted, "#no_bounds_check") && strings.contains(fmted, "#no_type_assert") &&
			strings.contains(fmted, "#const") && strings.contains(fmted, "#soa_split"),
			"formatter must preserve using import, stacked state flags, #const, and #soa_split:\n%s", fmted)

		org_src := "package p\nimport \"core:os\"\nusing import \"core:fmt\"\nf :: proc() { _ = os.args; println(1) }\n"
		doc_org: intel.Document
		testing.expect(t, intel.document_init(&doc_org, "org21.odin", context.allocator), "doc_org init")
		defer intel.document_destroy(&doc_org, context.allocator)
		_ = intel.document_update(&doc_org, org_src, 1)
		if act_o, ok_o := intel.plan_organize_imports(&doc_org, nil, context.temp_allocator); ok_o {
			org_out := intel.apply_text_edits(org_src, act_o.edits, context.temp_allocator)
			testing.expectf(t, strings.contains(org_out, "using import \"core:fmt\"") && !strings.contains(org_out, "using\nimport"),
				"plan_organize_imports must keep `using import` atomic:\n%s", org_out)
		}

		inv_do_src := "package p\ndone :: proc() {}\nf :: proc(c: bool) {\n\tif c do done()\n}\n"
		doc_id: intel.Document
		testing.expect(t, intel.document_init(&doc_id, "inv21.odin", context.allocator), "doc_id init")
		defer intel.document_destroy(&doc_id, context.allocator)
		_ = intel.document_update(&doc_id, inv_do_src, 1)
		acts_id := intel.get_code_actions(&doc_id, nil, nil, strings.index(inv_do_src, "if c"), -1, -1, context.temp_allocator)
		found_inv := false
		for a in acts_id {
			if strings.contains(a.title, "Invert") {
				found_inv = true
				inv_out := intel.apply_text_edits(inv_do_src, a.edits, context.temp_allocator)
				testing.expectf(t, strings.contains(inv_out, "do done()"),
					"Invert if on `if c do done()` must emit `do done()`:\n%s", inv_out)
			}
		}
		testing.expect(t, found_inv, "Invert if offered on `if c do done()`")

		sub_src := "package p\nBase :: struct { a: u8 }\nDerived :: struct {\n\t#subtype base: Base,\n\ta1: u8,\n\tx1: u64,\n\ta2: u8,\n\tx2: u64,\n\ta3: u8,\n\tx3: u64,\n}\n"
		reps_sub := intel.compute_struct_layouts_from_source(sub_src, nil, context.temp_allocator, "sub21.odin")
		found_der := false
		for rep in reps_sub {
			if rep.name != "Derived" do continue
			found_der = true
			testing.expectf(t, rep.total_size == 48 && rep.optimal_reordered_size == 40,
				"Derived layout with pinned #subtype should be 48 -> 40 bytes (got %d -> %d)", rep.total_size, rep.optimal_reordered_size)
			packed, ok_pk := intel.build_pack_struct_fields_edit(sub_src, rep, context.temp_allocator)
			testing.expect(t, ok_pk, "build_pack_struct_fields_edit should succeed on Derived")
			if ok_pk {
				testing.expectf(t, strings.index(packed, "#subtype base") < strings.index(packed, "x1: u64"),
					"build_pack_struct_fields_edit must keep #subtype pinned at offset 0:\n%s", packed)
			}
		}
		testing.expect(t, found_der, "Derived layout report found")

		// Code canvas escaped quote & Shift+Tab no-op redo preservation
		canv: cc.Canvas
		cc.canvas_init(&canv, "\"\\\"")
		defer cc.canvas_destroy(&canv)
		canv.auto_close_pairs = true
		canv.cursors[0] = cc.Cursor{pos = 2, anchor = 2} // between `\` and closing `"`
		mut_q := cc.canvas_insert_text(&canv, "\"", 1.0, true)
		testing.expectf(t, mut_q && cc.canvas_text(&canv) == "\"\\\"\"",
			"typing \" after \\ before closing \" must insert escaped quote (got %q)", cc.canvas_text(&canv))
		// Undo once to populate redo_stack, then press Shift+Tab on unindented line -> must NOT wipe redo_stack!
		_ = cc.canvas_undo(&canv)
		redo_before := len(canv.pt.redo_stack)
		canv.cursors[0] = cc.Cursor{pos = 0, anchor = 0}
		tab_mut := cc.canvas_tab(&canv, true, 2.0)
		testing.expect(t, !tab_mut && len(canv.pt.redo_stack) == redo_before && redo_before > 0,
			"no-op Shift+Tab on unindented line must return false and preserve redo_stack")
	}

	// D. Domain 2: Signed/large enum (#raw_union zero clobber), explicit-value bit_set backing/bits,
	//    Math_Expr 1E-3/1e-3, async Delay_Timer cross-proc State capture, Or_Branch typed f32,
	//    uncataloged pkg.fn(st.cfg) lift, 3-segment bit_field Quick-Bind, MaterialUBO bool/int lift->emit.
	{
		g: engine.Visual_Graph
		g.name = strings.clone("iter21_bp")
		defer engine.vg_destroy_graph(&g)
		engine.vg_ensure_default_spaces(&g)

		ed_err := engine.VG_Enum_Decl{
			name           = strings.clone("ErrCode"),
			backing_type   = strings.clone("i32"),
			variants       = make([dynamic]string),
			variant_values = make([dynamic]string),
		}
		append(&ed_err.variants, strings.clone("Err"), strings.clone("Timeout"))
		append(&ed_err.variant_values, strings.clone("-1"), strings.clone("1000"))
		append(&g.enums, ed_err)

		ed_flg := engine.VG_Enum_Decl{
			name           = strings.clone("HiFlags"),
			backing_type   = strings.clone("u8"),
			has_bitset     = true,
			bitset_name    = strings.clone("HiFlags_Set"),
			variants       = make([dynamic]string),
			variant_values = make([dynamic]string),
		}
		append(&ed_flg.variants, strings.clone("Low"), strings.clone("High"))
		append(&ed_flg.variant_values, strings.clone("0"), strings.clone("12"))
		append(&g.enums, ed_flg)

		bs_ty, bs_sz, _ := engine.vg_resolve_bitset_backing(&g, "HiFlags")
		testing.expectf(t, bs_ty == "u16" && bs_sz == 2,
			"bit_set for enum with max value 12 must pick u16 (got %s, sz=%d)", bs_ty, bs_sz)

		bf_d := engine.VG_Bit_Field_Decl{name = strings.clone("Bits"), backing_type = strings.clone("u16"), fields = make([dynamic]engine.VG_Bit_Field_Member)}
		append(&bf_d.fields, engine.VG_Bit_Field_Member{name = strings.clone("val"), type_name = strings.clone("u8"), bit_width = 5})
		append(&g.bit_fields, bf_d)

		append(&g.variables,
			engine.VG_Var_Decl{name = strings.clone("err_neg"), pin_type = .Enum_U8, custom_type_name = strings.clone("ErrCode"), default_u64 = transmute(u64)i64(-1), default_int = -1},
			engine.VG_Var_Decl{name = strings.clone("err_hi"),  pin_type = .Enum_U8, custom_type_name = strings.clone("ErrCode"), default_u64 = 1000, default_int = 1000},
			engine.VG_Var_Decl{name = strings.clone("e"),       pin_type = .Float,   default_f32 = 2.0},
			engine.VG_Var_Decl{name = strings.clone("sci_out"), pin_type = .Float},
			engine.VG_Var_Decl{name = strings.clone("packed"),  pin_type = .Struct_Val, custom_type_name = strings.clone("Bits")},
			engine.VG_Var_Decl{name = strings.clone("bf_i"),    pin_type = .Int},
		)

		ev := engine.vg_add_node(&g, .Event_Init, {0, 0})
		me := engine.vg_add_node(&g, .Math_Expr, {140, 120})
		if mn := engine.vg_find_node(&g, me); mn != nil {
			if mn.math_expr != "" do delete(mn.math_expr)
			mn.math_expr = strings.clone("e * 1E-3 + e * 1e-3")
			// Ensure `e` input pin is bound to `st.e`
			for &ip in mn.inputs do if ip.name == "e" do engine.vg_pin_set_bound_expr(&ip, "st.e")
		}
		set_sci := engine.vg_add_node(&g, .Set_Variable, {180, 0}, "sci_out")
		set_bfi := engine.vg_add_node(&g, .Set_Variable, {340, 0}, "bf_i")
		if sb := engine.vg_find_node(&g, set_bfi); sb != nil && len(sb.inputs) > 1 {
			engine.vg_pin_set_bound_expr(&sb.inputs[1], "st.packed.val")
		}
		sp_n := engine.vg_add_node(&g, .Spawn_Prefab, {500, 0})
		dl_n := engine.vg_add_node(&g, .Delay_Timer, {660, 0})
		ds_n := engine.vg_add_node(&g, .Destroy_Entity, {820, 0})
		or_n := engine.vg_add_node(&g, .Or_Branch, {960, 0})
		set_or := engine.vg_add_node(&g, .Set_Variable, {1120, 0}, "e")
		append(&g.wires,
			engine.VG_Wire{from_uid = ev, from_pin = 0, to_uid = set_sci, to_pin = 0},
			engine.VG_Wire{from_uid = me, from_pin = 0, to_uid = set_sci, to_pin = 1},
			engine.VG_Wire{from_uid = set_sci, from_pin = 0, to_uid = set_bfi, to_pin = 0},
			engine.VG_Wire{from_uid = set_bfi, from_pin = 0, to_uid = sp_n, to_pin = 0},
			engine.VG_Wire{from_uid = sp_n, from_pin = 0, to_uid = dl_n, to_pin = 0},
			engine.VG_Wire{from_uid = dl_n, from_pin = 1, to_uid = ds_n, to_pin = 0},
			engine.VG_Wire{from_uid = sp_n, from_pin = 1, to_uid = ds_n, to_pin = 1},
			engine.VG_Wire{from_uid = ds_n, from_pin = 0, to_uid = or_n, to_pin = 0},
			engine.VG_Wire{from_uid = or_n, from_pin = 0, to_uid = set_or, to_pin = 0},
			engine.VG_Wire{from_uid = or_n, from_pin = 2, to_uid = set_or, to_pin = 1},
		)

		// 1. Live eval: signed `-1` and large `1000` enum values must NOT be clobbered by val_u8!
		bb: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb)
		engine.vg_sync_blackboard(&g, &bb)
		testing.expect_value(t, transmute(i64)bb.slots[0].val_u64, i64(-1))
		testing.expect_value(t, transmute(i64)bb.slots[1].val_u64, i64(1000))

		// 2. Transpiler: 1E-3 & 1e-3 intact, cross-delay `_delay_cap_` capture, Or_Branch `f32(0)`, `i32(st.packed.val)`
		em := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "iter21_bp")
		testing.expectf(t, strings.contains(em, "1E-3") && strings.contains(em, "1e-3") && !strings.contains(em, "1f32(math.E)"),
			"Math_Expr must preserve scientific literals 1E-3 and 1e-3:\n%s", em)
		testing.expectf(t, strings.contains(em, "_delay_cap_") && strings.contains(em, "st._delay_cap_") && strings.contains(em, ":= st._delay_cap_"),
			"Async Delay_Timer must capture pre-delay exec outputs onto State:\n%s", em)
		testing.expectf(t, strings.contains(em, ":= f32(0)"),
			"Or_Branch unwired Float default must emit typed f32(0):\n%s", em)
		testing.expectf(t, strings.contains(em, "i32(st.packed.val)"),
			"3-segment bit_field Quick-Bind must cast u8->i32:\n%s", em)

		// 3. Uncataloged pkg.fn(st.cfg) lift -> transpile must NOT emit f32(st.cfg)
		uncat_src := "package uncat21\nimport mypkg \"core:os\"\nConfig :: struct { a: i32 }\nState :: struct { cfg: Config }\n@(event = \"init\")\non_init :: proc(st: ^State) {\n\tmypkg.apply(st.cfg)\n}\n"
		g_uc: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_uc)
		_, ok_uc := engine.vg_lift_odin_source_to_graph(&g_uc, uncat_src, "uncat21")
		testing.expect(t, ok_uc, "uncat21 lift must succeed")
		em_uc := vs.transpile_graph_to_clean_v2_odin(&g_uc, "", context.temp_allocator, "uncat21")
		testing.expectf(t, !strings.contains(em_uc, "f32(st.cfg)"),
			"Uncataloged call with struct state arg must never emit f32(st.cfg):\n%s", em_uc)

		// 4. Material Studio V2: MaterialUBO with bool/int fields lifted and re-emitted with valid float-packed casts
		sh21 := `#version 450
#include "mat_lib/haati_surface.glsl"
layout(set = 3, binding = 1) uniform MaterialUBO {
    bool use_rim;
    int steps;
} ubo;
void surface_eval(in HaatiSurfaceInput inp, out HaatiSurfaceOutput o) {
    o.albedo = vec3(0.5);
    if (ubo.use_rim) { o.roughness = float(ubo.steps) * 0.1; } else { o.roughness = 0.5; }
    o.metallic = 0.0; o.emissive = vec3(0.0); o.alpha = 1.0; o.normal_ts = vec3(0.0, 0.0, 1.0);
}
`
		cat21: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat21)
		mat_studio.glsl_catalog_refresh(&cat21, "assets/shaders/lib", context.allocator)
		mg21, ok_m21, _, _ := mat_studio.mat_v2_lift_glsl_to_graph(sh21, &cat21, "iter21mat", context.allocator)
		defer mat_studio.mat_graph_v2_destroy(&mg21)
		testing.expect(t, ok_m21, "MaterialUBO bool/int shader must lift")
		em_m21, ok_em21, _ := mat_studio.mat_v2_emit_glsl(&mg21, &cat21, context.temp_allocator)
		testing.expectf(t, ok_em21 && strings.contains(em_m21, "(haati_ubo.use_rim >= 0.5)") && strings.contains(em_m21, "int(round(haati_ubo.steps))"),
			"MaterialUBO bool/int fields referenced via ubo.* must re-emit float-packed casts:\n%s", em_m21)
	}
}

@(test)
test_v01_iter22_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A. Domain 4: Engine scripts unlocked with [ENGINE] badge + external OS paths blocked + catalog `.bodin` reachability closure.
	{
		testing.expect(t, cs.is_engine_script_path("haati/engine/scene.odin") && !cs.is_protected_readonly_script_path("haati/engine/scene.odin"),
			"engine scripts must carry [ENGINE] badge while staying unlocked for user editing")
		when ODIN_OS == .Windows {
			testing.expect(t, cs.is_protected_readonly_script_path("C:/Windows/Temp/outside22.odin"),
				"files outside both Project and Engine roots must remain read-only")
		}

		root := "builds/_iter22_bodin_closure"
		stage := "builds/_iter22_bodin_closure_stage"
		_ = os.remove_all(root)
		_ = os.remove_all(stage)
		defer {
			_ = os.remove_all(root)
			_ = os.remove_all(stage)
		}
		_ = os.make_directory_all(strings.concatenate({root, "/assets/scripts"}, context.temp_allocator))
		_ = os.make_directory_all(strings.concatenate({root, "/library"}, context.temp_allocator))

		tex_guid   := "11111111-2222-3333-4444-555555555555"
		scene_guid := "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
		unused_g   := "99999999-8888-7777-6666-555555555555"

		_ = os.write_entire_file(strings.concatenate({root, "/assets/boot.scene"}, context.temp_allocator), transmute([]u8)string("graph_path = \"assets/scripts/spawner.bodin\"\n"))
		_ = os.write_entire_file(strings.concatenate({root, "/assets/scripts/spawner.bodin"}, context.temp_allocator), transmute([]u8)strings.concatenate({"HBDN3_SPAWN_REF ", tex_guid}, context.temp_allocator))
		_ = os.write_entire_file(strings.concatenate({root, "/assets/used.txt"}, context.temp_allocator), transmute([]u8)string("used"))
		_ = os.write_entire_file(strings.concatenate({root, "/assets/unused.txt"}, context.temp_allocator), transmute([]u8)string("unused"))

		cf := catalog.File{
			version = catalog.VERSION,
			assets  = make(map[string]catalog.Entry, 4, context.temp_allocator),
		}
		cf.assets[scene_guid] = catalog.Entry{path = "assets/boot.scene"}
		cf.assets[tex_guid]   = catalog.Entry{path = "assets/used.txt"}
		cf.assets[unused_g]   = catalog.Entry{path = "assets/unused.txt"}
		cat_p := strings.concatenate({root, "/library/catalog.bin"}, context.temp_allocator)
		testing.expect(t, catalog.save(&cf, cat_p), "save test catalog")
		testing.expect(t, catalog.export_from(cat_p, stage, "assets/boot.scene", root), "export boot closure with bodin ref")
		testing.expect(t, os.exists(strings.concatenate({stage, "/assets/used.txt"}, context.temp_allocator)),
			"asset referenced only inside a scene-referenced .bodin must ship in boot closure")
		testing.expect(t, !os.exists(strings.concatenate({stage, "/assets/unused.txt"}, context.temp_allocator)),
			"unreferenced asset must not ship in boot closure")
		testing.expect(t, os.exists(strings.concatenate({stage, "/assets/scripts/spawner.bodin"}, context.temp_allocator)),
			"referenced non-catalog .bodin must be staged into data_dir")
	}

	// B. Domain 3: Formatter proc tags / #must_tail / #unroll(4) / unnamed result flag,
	//    struct_layout #max_field_align / Maybe(^int) / bit_set / single-line using pack,
	//    extract-proc #by_ptr, and Alt+Up full-line selection remap.
	{
		fmt_src := "package p\nLookup :: proc(k: string) -> (int, bool) #optional_ok\nvery_long_procedure_name_exceeding_one_hundred_columns :: proc(first_argument: int, second_argument: int, third_argument: int) -> (#no_alias ^int) {\n\t#unroll(4) for i in 0..<4 {\n\t\t_ = i\n\t}\n\treturn #must_tail helper()\n}\n"
		fmt_out, ok_f := odin_fmt.format_odin_source(fmt_src, allocator = context.temp_allocator)
		testing.expect(t, ok_f, "format_source must succeed")
		testing.expectf(t, !strings.contains(fmt_out, "\\ {"),
			"long proc header must never emit illegal mid-line `\\ {`:\n%s", fmt_out)
		testing.expectf(t, strings.contains(fmt_out, "#optional_ok"),
			"Proc_Type #optional_ok must be preserved:\n%s", fmt_out)
		testing.expectf(t, strings.contains(fmt_out, "#must_tail"),
			"#must_tail on Call_Expr must be preserved:\n%s", fmt_out)
		testing.expectf(t, strings.contains(fmt_out, "#unroll(4)"),
			"#unroll(4) arguments must be preserved:\n%s", fmt_out)
		testing.expectf(t, strings.contains(fmt_out, "#no_alias"),
			"unnamed result #no_alias flag must be preserved:\n%s", fmt_out)

		lay_src := "package p\nSmall :: enum { A, B, C, D }\nMax1 :: struct #max_field_align(1) { a: u8, b: u64 }\nOptPtr :: struct { p: union #maybe { ^int }, s: bit_set[Small] }\nBase :: struct { x: u8 }\nInlineUse :: struct { using base: Base, a1: u8, x1: u64, a2: u8, x2: u64 }\n"
		reps := intel.compute_struct_layouts_from_source(lay_src, nil, context.temp_allocator, "lay22.odin")
		for r in reps {
			if r.name == "Max1" {
				testing.expectf(t, r.total_size == 9 && r.alignment == 1 && r.total_pad_bytes == 0,
					"#max_field_align(1) must report 9 B / align 1 / 0 pad (got %d/%d/%d)", r.total_size, r.alignment, r.total_pad_bytes)
			} else if r.name == "OptPtr" {
				testing.expectf(t, len(r.fields) == 2 && r.fields[0].size == 8 && r.fields[1].size == 1,
					"union #maybe { ^int } must be 8 B and bit_set[Small] 1 B (got %d, %d)", r.fields[0].size, r.fields[1].size)
			} else if r.name == "InlineUse" {
				packed, ok_pk := intel.build_pack_struct_fields_edit(lay_src, r, context.temp_allocator, force_sort = true)
				testing.expectf(t, ok_pk && strings.contains(packed, "\tusing base: Base,") && !strings.contains(packed, "{ using"),
					"single-line using struct pack must keep `using` attached to field:\n%s", packed)
			}
		}

		bp_src := "package p\nBig :: struct { x: f32 }\nf :: proc(#by_ptr b: Big) -> f32 {\n\ty := b.x + 1.0\n\treturn y\n}\n"
		doc_bp: intel.Document
		testing.expect(t, intel.document_init(&doc_bp, "bp22.odin", context.allocator), "doc_bp init")
		defer intel.document_destroy(&doc_bp, context.allocator)
		_ = intel.document_update(&doc_bp, bp_src, 1)
		s0 := strings.index(bp_src, "y := b.x + 1.0")
		s1 := s0 + len("y := b.x + 1.0")
		if act_ex, ok_ex := intel.plan_extract_procedure(&doc_bp, nil, nil, s0, s1, "calc", context.temp_allocator); ok_ex {
			ex_out := intel.apply_text_edits(bp_src, act_ex.edits, context.temp_allocator)
			testing.expectf(t, strings.contains(ex_out, "#by_ptr b: Big") && !strings.contains(ex_out, "b: ^Big"),
				"plan_extract_procedure must preserve `#by_ptr b: Big`:\n%s", ex_out)
		}

		canv: cc.Canvas
		cc.canvas_init(&canv, "line0\nline1\nline2\n")
		defer cc.canvas_destroy(&canv)
		// Full-line selection of line1: anchor=6 ('l'), pos=12 (start of line2 after '\n')
		canv.cursors[0] = cc.Cursor{anchor = 6, pos = 12}
		moved := cc.canvas_move_lines(&canv, -1, 1.0)
		testing.expectf(t, moved && canv.cursors[0].anchor == 0 && canv.cursors[0].pos == 6,
			"Alt+Up full-line selection must move cleanly to [0, 6] (got [%d, %d])", canv.cursors[0].anchor, canv.cursors[0].pos)
	}

	// C. Domain 1: sdf_body_set_shape CoM origin preservation + XPBD CCD >120 m/s + CSG hull side-color merge guard.
	{
		sw := sdf.sdf_world_create()
		defer sdf.sdf_world_destroy(sw)
		sw.config.gravity = {0, 0, 0}
		sw.config.use_multithreading = false
		sw.config.use_linearized_solver = false

		// 1. Compound with off-center sub-box -> non-zero com_local; sdf_body_set_shape must NOT teleport origin_w
		subs := [?]sdf.SDF_Sub_Shape{{
			shape = sdf.SDF_Shape{kind = .Box, half_extents = {0.5, 0.5, 0.5}},
			local_pos = {2.0, 0.0, 0.0},
			local_rot = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
		}}
		bid := sdf.sdf_add_compound(sw, subs[:], {1.0, 2.0, 3.0}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Dynamic)
		orig_before, _, _ := sdf.sdf_body_get_pose(sw, bid)
		sw.bodies[bid].has_inertia_rot = true
		sw._sap_dirty = false
		sdf.sdf_body_set_shape(sw, bid, sdf.SDF_Shape{kind = .Box, half_extents = {0.5, 0.5, 0.5}, local_aabb_min = {-0.5, -0.5, -0.5}, local_aabb_max = {0.5, 0.5, 0.5}})
		orig_after, _, _ := sdf.sdf_body_get_pose(sw, bid)
		testing.expectf(t, math.abs(orig_after.x - orig_before.x) < 1e-4 && !sw.bodies[bid].has_inertia_rot && sw._sap_dirty,
			"sdf_body_set_shape must preserve origin_w, clear has_inertia_rot, and set _sap_dirty (before=%v after=%v)", orig_before, orig_after)

		// 2. XPBD CCD projectile moving at 250 m/s must NOT be throttled to 120 m/s in _derive_vel_worker
		fast := sdf.sdf_add_sphere(sw, {0, 10, 0}, 0.25, .Dynamic)
		sw.bodies[fast].continuous_cd = true
		sw.bodies[fast].vel = {250.0, 0, 0}
		sdf.sdf_world_step(sw, 1.0 / 60.0)
		testing.expectf(t, sw.bodies[fast].vel.x > 200.0,
			"XPBD _derive_vel_worker must allow continuous_cd up to 400 m/s (got %f)", sw.bodies[fast].vel.x)

		// 3. csg_clean_and_simplify_hulls must NOT merge adjacent hulls with different plane colors
		hulls := make([dynamic]cad_csg.CSG_Convex, 0, 2)
		defer {
			for &h in hulls do cad_csg.convex_destroy(&h)
			delete(hulls)
		}
		h0, ok0 := cad_csg.csg_make_primitive_convex(.Box, {0, 0, 0}, {1, 1, 1}, 0, {255, 0, 0, 255}, 0.5, 0, true, 1)
		h1, ok1 := cad_csg.csg_make_primitive_convex(.Box, {1, 0, 0}, {1, 1, 1}, 0, {0, 255, 0, 255}, 0.5, 0, true, 2)
		if ok0 && ok1 {
			append(&hulls, h0, h1)
			merged_n := cad_csg.csg_clean_and_simplify_hulls(&hulls)
			testing.expectf(t, merged_n == 0 && len(hulls) == 2,
				"csg_clean_and_simplify_hulls must not drop plane color when merging (merged=%d len=%d)", merged_n, len(hulls))
		}
	}

	// D. Domain 2: Hot_Slot signed enum f32/f64 + By_Reference u8 safe read, bit_set lower-shift layout,
	//    transpiler loop_N: #reverse, Make_Struct using_parent_name, time-1 % 2, and Material Studio #ifdef blocks.
	{
		s_neg := hot.Hot_Slot{pin_type = .Enum_U8, val_u64 = transmute(u64)i64(-3), flags = hot.HOT_SLOT_FLAG_SIGNED}
		testing.expectf(t, hot.slot_read_f32(&s_neg) == -3.0 && hot.slot_read_f64(&s_neg) == -3.0,
			"slot_read_f32/f64 must sign-extend signed Enum_U8 (got %f, %f)", hot.slot_read_f32(&s_neg), hot.slot_read_f64(&s_neg))
		buf_u8 := [4]u8{7, 0xFF, 0xFF, 0xFF}
		s_ref_u8 := hot.Hot_Slot{pin_type = .U8, pass_mode = .By_Reference, ref_ptr = &buf_u8[0], byte_size = 1}
		testing.expectf(t, hot.slot_read_int(&s_ref_u8) == 7,
			"slot_read_int on By_Reference .U8 must read 1 byte cleanly (got %d)", hot.slot_read_int(&s_ref_u8))

		g: engine.Visual_Graph
		g.name = strings.clone("iter22_bp")
		defer engine.vg_destroy_graph(&g)
		engine.vg_ensure_default_spaces(&g)

		// Negative & >=64 bit_set layout matching Odin compiler
		ed_hi := engine.VG_Enum_Decl{
			name           = strings.clone("HiBits"),
			backing_type   = strings.clone("u8"),
			has_bitset     = true,
			variants       = make([dynamic]string),
			variant_values = make([dynamic]string),
		}
		append(&ed_hi.variants, strings.clone("A"), strings.clone("B"))
		append(&ed_hi.variant_values, strings.clone("60"), strings.clone("70"))
		append(&g.enums, ed_hi)
		bs_bk, bs_sz, _ := engine.vg_resolve_bitset_backing(&g, "HiBits")
		bi_a, ok_a := engine.vg_bitset_enum_bit_index(&g, "HiBits", 60)
		bi_b, ok_b := engine.vg_bitset_enum_bit_index(&g, "HiBits", 70)
		testing.expectf(t, bs_bk == "u16" && bs_sz == 2 && ok_a && bi_a == 0 && ok_b && bi_b == 10,
			"bit_set[HiBits{60,70}] must match Odin lower=60 u16 layout (got %s/%d bits %d,%d)", bs_bk, bs_sz, bi_a, bi_b)

		// Struct inheritance Make_Struct nested `_base = Base{...}` + time-1 % 2 Math_Expr
		sd_base := engine.VG_Struct_Decl{name = strings.clone("Base"), fields = make([dynamic]engine.VG_Struct_Field)}
		append(&sd_base.fields, engine.VG_Struct_Field{name = strings.clone("x"), pin_type = .Float})
		sd_child := engine.VG_Struct_Decl{name = strings.clone("Child"), using_parent_name = strings.clone("Base"), fields = make([dynamic]engine.VG_Struct_Field)}
		append(&sd_child.fields, engine.VG_Struct_Field{name = strings.clone("y"), pin_type = .Float})
		append(&g.structs, sd_base, sd_child)
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("c"), pin_type = .Struct_Val, custom_type_name = strings.clone("Child")})
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("m"), pin_type = .Float})

		ev_u := engine.vg_add_node(&g, .Event_Init, {0, 0})
		ms_u := engine.vg_add_node(&g, .Make_Struct, {200, 0})
		if msn := engine.vg_find_node(&g, ms_u); msn != nil {
			if msn.target_var_or_type != "" do delete(msn.target_var_or_type)
			msn.target_var_or_type = strings.clone("Child")
			engine.vg_sync_struct_node_pins(&g, msn)
			if len(msn.inputs) >= 2 {
				msn.inputs[0].default_f32 = 3.0
				msn.inputs[1].default_f32 = 4.0
			}
		}
		sc_u := engine.vg_add_node(&g, .Set_Variable, {400, 0})
		if scn := engine.vg_find_node(&g, sc_u); scn != nil {
			if scn.var_name != "" do delete(scn.var_name)
			scn.var_name = strings.clone("c")
			scn.inputs[1].pin_type = .Struct_Val
			if scn.inputs[1].custom_type_name != "" do delete(scn.inputs[1].custom_type_name)
			scn.inputs[1].custom_type_name = strings.clone("Child")
		}
		me_u := engine.vg_add_node(&g, .Math_Expr, {400, 150})
		if men := engine.vg_find_node(&g, me_u); men != nil {
			if men.math_expr != "" do delete(men.math_expr)
			men.math_expr = strings.clone("time-1 % 2")
			engine.vg_sync_math_expr_pins(&g, men)
		}
		sm_u := engine.vg_add_node(&g, .Set_Variable, {600, 0})
		if smn := engine.vg_find_node(&g, sm_u); smn != nil {
			if smn.var_name != "" do delete(smn.var_name)
			smn.var_name = strings.clone("m")
		}
		// Reverse labeled for-loop containing Switch_Value -> Break_Loop
		fl_u := engine.vg_add_node(&g, .For_Loop, {800, 0})
		if fln := engine.vg_find_node(&g, fl_u); fln != nil {
			fln.for_mode = .Range_Half_Open
			fln.loop_reverse = true
		}
		sw_u := engine.vg_add_node(&g, .Switch_Value, {1000, 0})
		br_u := engine.vg_add_node(&g, .Break_Loop, {1200, 0})

		append(&g.wires,
			engine.VG_Wire{from_uid = ev_u, from_pin = 0, to_uid = sc_u, to_pin = 0},
			engine.VG_Wire{from_uid = ms_u, from_pin = 0, to_uid = sc_u, to_pin = 1},
			engine.VG_Wire{from_uid = sc_u, from_pin = 0, to_uid = sm_u, to_pin = 0},
			engine.VG_Wire{from_uid = me_u, from_pin = 0, to_uid = sm_u, to_pin = 1},
			engine.VG_Wire{from_uid = sm_u, from_pin = 0, to_uid = fl_u, to_pin = 0},
			engine.VG_Wire{from_uid = fl_u, from_pin = 0, to_uid = sw_u, to_pin = 0},
			engine.VG_Wire{from_uid = sw_u, from_pin = 0, to_uid = br_u, to_pin = 0},
		)

		em22 := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "iter22_bp")
		testing.expectf(t, strings.contains(em22, "Child{_base = Base{x = 3}, y = 4}"),
			"Make_Struct with using_parent_name must emit nested _base literal:\n%s", em22)
		testing.expectf(t, strings.contains(em22, "-math.mod(f32(1), f32(2))") && !strings.contains(em22, "math.mod(f32(f32(0)-1)"),
			"Math_Expr `time-1 %% 2` must NOT treat `time` as scientific notation:\n%s", em22)
		testing.expectf(t, strings.contains(em22, ": #reverse for") && !strings.contains(em22, "#reverse loop_"),
			"reverse labeled loop must emit `loop_N: #reverse for`:\n%s", em22)

		// Material Studio V2: `#ifdef ... #else ... #endif` stays atomic both at top-level and inside surface_eval
		sh22 := `#version 450
#include "mat_lib/haati_surface.glsl"
#ifdef USE_FAST
float helper22(float x) { return x; }
#else
float helper22(float x) { return x * x; }
#endif
layout(set = 3, binding = 1) uniform MaterialUBO {
    float k;
} haati_ubo;
void surface_eval(in HaatiSurfaceInput inp, out HaatiSurfaceOutput o) {
#ifdef USE_RED
    o.albedo = vec3(1.0, 0.0, 0.0);
#else
    o.albedo = vec3(0.0, 0.0, 1.0);
#endif
    o.roughness = helper22(haati_ubo.k);
    o.metallic = 0.0; o.emissive = vec3(0.0); o.alpha = 1.0; o.normal_ts = vec3(0.0, 0.0, 1.0);
}
`
		cat22: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat22)
		mat_studio.glsl_catalog_refresh(&cat22, "assets/shaders/lib", context.allocator)
		mg22, ok_m22, _, _ := mat_studio.mat_v2_lift_glsl_to_graph(sh22, &cat22, "iter22mat", context.allocator)
		defer mat_studio.mat_graph_v2_destroy(&mg22)
		testing.expect(t, ok_m22, "preprocessor shader must lift")
		em_m22, ok_em22, _ := mat_studio.mat_v2_emit_glsl(&mg22, &cat22, context.temp_allocator)
		i_if := strings.index(em_m22, "#ifdef USE_FAST")
		i_fn1 := strings.index(em_m22, "return x;")
		i_el := strings.index(em_m22, "#else")
		i_fn2 := strings.index(em_m22, "return x * x;")
		testing.expectf(t, ok_em22 && i_if >= 0 && i_fn1 > i_if && i_el > i_fn1 && i_fn2 > i_el,
			"top-level #ifdef/#else/#endif helper must stay atomic without splitting:\n%s", em_m22)
		r_if := strings.index(em_m22, "#ifdef USE_RED")
		r_red := strings.index(em_m22, "vec3(1.0, 0.0, 0.0)")
		r_blu := strings.index(em_m22, "vec3(0.0, 0.0, 1.0)")
		r_el := r_if >= 0 ? strings.index(em_m22[r_if:], "#else") : -1
		testing.expectf(t, r_if >= 0 && r_el > 0 && r_red > r_if && r_red < r_if + r_el && r_blu > r_if + r_el,
			"surface_eval #ifdef/#else/#endif assignments must stay inside their respective branches:\n%s", em_m22)
	}
}

@(test)
test_v01_iter23_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Domain 4: engine read-only protection covers external/ProjectSettings/version/tests/*.odin
	{
		testing.expect(t, engine.path_is_readonly_engine_asset("haati/external/foo.odin"), "haati/external must be readonly")
		testing.expect(t, engine.path_is_readonly_engine_asset("haati/ProjectSettings/audio.json"), "haati/ProjectSettings must be readonly")
		testing.expect(t, engine.path_is_readonly_engine_asset("haati/version"), "haati/version must be readonly")
		testing.expect(t, engine.path_is_readonly_engine_asset("haati/tests/some_test.odin"), "haati/tests/*.odin must be readonly")
		testing.expect(t, !engine.path_is_readonly_engine_asset("haati/tests/fixtures/_tmp_probe/a.scene"), "ODIN_TEST fixtures remain writable")
	}

	// 2. Domain 3: formatter named `_` returns, `#no_bounds_check` expr, long `proc do`; struct_layout inline `/* */`, `#simd`, `#soa^`, `Maybe(^T)`; multi-cursor move_lines
	{
		src_fmt := "package p\n" +
			"a :: proc() -> (_: int, err: bool) { return 0, false }\n" +
			"b :: proc() -> (val: int, _: bool) { return 0, false }\n" +
			"c :: proc() -> (_: int = 0) { return }\n" +
			"d :: proc(xs: []int) -> int { return #no_bounds_check xs[0] }\n" +
			"long_do :: proc(alpha_param: int, beta_param: int, gamma_param: int, delta_param: int, epsilon_param: int) do _ = alpha_param + beta_param\n"
		out_f, ok_f := odin_fmt.format_odin_source(src_fmt, allocator = context.temp_allocator)
		testing.expectf(t, ok_f && strings.contains(out_f, "(_: int, err: bool)") &&
			strings.contains(out_f, "(val: int, _: bool)") &&
			strings.contains(out_f, "(_: int = 0)") &&
			strings.contains(out_f, "#no_bounds_check xs[0]"),
			"formatter must preserve named `_` results and `#no_bounds_check` expr:\n%s", out_f)
		// Long `proc(...) do ...` must keep `proc` and `do` on the same line
		for ln in strings.split_lines(out_f, context.temp_allocator) {
			if strings.contains(ln, "long_do :: proc(") {
				testing.expectf(t, strings.contains(ln, ") do "), "long proc do must stay single-line:\n%s", out_f)
			}
		}

		src_sl := "package p\n" +
			"InlineCmt :: struct {\n" +
			"\ta: u8,\n" +
			"\tb: /* keep me */ i64,\n" +
			"\tc: u8,\n" +
			"}\n" +
			"SpecTypes :: struct {\n" +
			"\tv: #simd[4]f32,\n" +
			"\tp: #soa^int,\n" +
			"\tm: Maybe(^int),\n" +
			"}\n"
		reps := intel.compute_struct_layouts_from_source(src_sl, nil, context.temp_allocator, "iter23_sl.odin")
		for rep in reps {
			if rep.name == "InlineCmt" {
				packed, ok_ed := intel.build_pack_struct_fields_edit(src_sl, rep, context.temp_allocator, force_sort = true)
				testing.expectf(t, ok_ed && strings.contains(packed, "b: /* keep me */ i64,") && !strings.contains(packed, "b:, /*"),
					"struct packer must never insert comma before inline /* comment */:\n%s", packed)
			} else if rep.name == "SpecTypes" {
				testing.expectf(t, len(rep.fields) == 3 &&
					rep.fields[0].size == 16 && rep.fields[0].align == 16 &&
					rep.fields[1].size == 16 && rep.fields[1].align == 8 &&
					rep.fields[2].size == 8  && rep.fields[2].align == 8,
					"SpecTypes layout mismatch: f0=(%d,%d) f1=(%d,%d) f2=(%d,%d)",
					len(rep.fields) > 0 ? rep.fields[0].size : -1, len(rep.fields) > 0 ? rep.fields[0].align : -1,
					len(rep.fields) > 1 ? rep.fields[1].size : -1, len(rep.fields) > 1 ? rep.fields[1].align : -1,
					len(rep.fields) > 2 ? rep.fields[2].size : -1, len(rep.fields) > 2 ? rep.fields[2].align : -1)
			}
		}

		// Multi-cursor canvas_move_lines must not teleport an independent secondary cursor at line l2+1 col 0
		cv: cc.Canvas
		cc.canvas_init(&cv, "aaa\nbbb\nccc\n", context.allocator)
		defer cc.canvas_destroy(&cv)
		clear(&cv.cursors)
		append(&cv.cursors, cc.Cursor{anchor = 4, pos = 4}, cc.Cursor{anchor = 8, pos = 8}) // line 1 col 0 (primary), line 2 col 0 (secondary)
		cv.primary_idx = 0
		testing.expect(t, cc.canvas_move_lines(&cv, -1, 1.0), "Alt+Up move must succeed")
		has_l2_col0 := false
		for cur in cv.cursors {
			if cur.pos == 8 && cur.anchor == 8 do has_l2_col0 = true
		}
		testing.expectf(t, has_l2_col0, "secondary cursor at line 2 col 0 must stay at offset 8 on Alt+Up (got cursors: %v)", cv.cursors[:])
	}

	// 3. Domain 2: hot_api signed enum i8 + u16 bit_set defaults, OOB-safe vec4 By_Reference,
	//    64-bit Odin Function VM math, transpiler gameplay vec4 + 0-var st + bit_field b8/u16le + using_field_name + Material Studio preprocessor
	{
		Err23 :: enum i8 { Fail = -1, Ok = 0 }
		Wide23 :: enum u8 { A = 0, B = 10 }
		St23 :: struct {
			err:  Err23 `default:"-1"`,
			mask: bit_set[Wide23; u16] `default:"5"`,
		}
		fdescs: [4]hot.Hot_State_Field_Desc
		nbufs: [4][64]byte
		sch, _ := hot.build_state_schema(St23, fdescs[:], nbufs[:])
		testing.expectf(t, sch.field_count == 2 && fdescs[0].has_default && fdescs[0].default_bytes[0] == 0xFF &&
			fdescs[1].has_default && fdescs[1].default_bytes[0] == 5 && fdescs[1].default_bytes[1] == 0,
			"build_state_schema must parse signed enum i8 (-1) and u16 bit_set (5) defaults")

		b1: u8 = 42
		s_u8_ref := hot.Hot_Slot{pin_type = .U8, pass_mode = .By_Reference, ref_ptr = &b1, byte_size = 1}
		v4_safe := hot.slot_read_vec4(&s_u8_ref)
		testing.expectf(t, v4_safe == ([4]f32{}), "slot_read_vec4 on By_Reference .U8 must return zero without OOB read")

		// 64-bit Odin int arithmetic in VM mode (`1000000 * 1000000 = 1000000000000`)
		g_vm: engine.Visual_Graph
		g_vm.name = strings.clone("iter23_vm64")
		defer engine.vg_destroy_graph(&g_vm)
		engine.vg_ensure_default_spaces(&g_vm)
		append(&g_vm.variables, engine.VG_Var_Decl{name = strings.clone("out64"), pin_type = .Int64})
		ev0 := engine.vg_add_node(&g_vm, .Event_Init, {0, 0})
		fn_u := engine.vg_add_node(&g_vm, .Odin_Function_Node, {200, 0})
		if fn := engine.vg_find_node(&g_vm, fn_u); fn != nil {
			fn.is_pure = true
			if fn.odin_body != "" do delete(fn.odin_body)
			fn.odin_body = strings.clone("x := 1000000\nx *= 1000000\nreturn i64(x)")
			for &p in fn.inputs {
				if p.name != "" do delete(p.name)
				if p.default_str != "" do delete(p.default_str)
				if p.custom_type_name != "" do delete(p.custom_type_name)
				if p.bound_expr != "" do delete(p.bound_expr)
			}
			for &p in fn.outputs {
				if p.name != "" do delete(p.name)
				if p.default_str != "" do delete(p.default_str)
				if p.custom_type_name != "" do delete(p.custom_type_name)
				if p.bound_expr != "" do delete(p.bound_expr)
			}
			clear(&fn.inputs)
			clear(&fn.outputs)
			append(&fn.outputs, engine.VG_Pin_Def{name = strings.clone("res"), pin_type = .Int64})
		}
		sv_u := engine.vg_add_node(&g_vm, .Set_Variable, {400, 0}, "out64")
		append(&g_vm.wires,
			engine.VG_Wire{from_uid = ev0, from_pin = 0, to_uid = sv_u, to_pin = 0},
			engine.VG_Wire{from_uid = fn_u, from_pin = 0, to_uid = sv_u, to_pin = 1},
		)
		bb_vm: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb_vm)
		engine.vg_eval_event_live(&g_vm, &bb_vm, {}, 1.0 / 60.0, .Event_Init)
		testing.expectf(t, bb_vm.slots[0].val_i64 == 1000000000000,
			"VM Odin_Function_Node must keep 64-bit Odin int arithmetic (got %d)", bb_vm.slots[0].val_i64)

		// Transpiler: 0-var Event_On_Gameplay_Event -> Delay_Timer -> Vec([4]f32) capture + st: ^State
		g_gp: engine.Visual_Graph
		g_gp.name = strings.clone("iter23_gp")
		defer engine.vg_destroy_graph(&g_gp)
		engine.vg_ensure_default_spaces(&g_gp)
		gp_ev := engine.vg_add_node(&g_gp, .Event_On_Gameplay_Event, {0, 0})
		if n := engine.vg_find_node(&g_gp, gp_ev); n != nil {
			if n.action_name != "" do delete(n.action_name)
			n.action_name = strings.clone("Hit")
		}
		dl_u := engine.vg_add_node(&g_gp, .Delay_Timer, {200, 0})
		pr_u := engine.vg_add_node(&g_gp, .Print_String, {400, 0})
		ac_u := engine.vg_add_node(&g_gp, .Auto_Cast, {300, 120})
		if acn := engine.vg_find_node(&g_gp, ac_u); acn != nil && len(acn.inputs) > 0 && len(acn.outputs) > 0 {
			acn.inputs[0].pin_type = .Vec4
			acn.outputs[0].pin_type = .String
		}
		append(&g_gp.wires,
			engine.VG_Wire{from_uid = gp_ev, from_pin = 0, to_uid = dl_u, to_pin = 0},
			engine.VG_Wire{from_uid = dl_u, from_pin = 1, to_uid = pr_u, to_pin = 0},
			engine.VG_Wire{from_uid = gp_ev, from_pin = 3, to_uid = ac_u, to_pin = 0},
			engine.VG_Wire{from_uid = ac_u, from_pin = 0, to_uid = pr_u, to_pin = 1},
		)
		em_gp := vs.transpile_graph_to_clean_v2_odin(&g_gp, "", context.temp_allocator, "iter23_gp")
		testing.expectf(t, strings.contains(em_gp, "_delay_cap_") && strings.contains(em_gp, ": [4]f32") && strings.contains(em_gp, "st: ^State, "),
			"Gameplay_Event Vec delay capture must use [4]f32 and emit st: ^State on 0-var graph:\n%s", em_gp)

		// Transpiler: bit_field b8 / u16le Make_Struct + Break_Struct + Quick-Bind + code-authored `using base: Base`
		src_u := "package iter23_u\nBase :: struct { hp: f32 }\nChild :: struct {\n\tusing base: Base,\n\tarmor: f32,\n}\nFlags :: bit_field u32 {\n\tactive: b8 | 1,\n\tcount: u16le | 15,\n}\nState :: struct {\n\tf: Flags,\n}\n"
		g_u: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_u)
		_, ok_lu := engine.vg_lift_odin_source_to_graph(&g_u, src_u, "iter23_u", context.temp_allocator)
		testing.expect(t, ok_lu, "iter23_u lift must succeed")
		found_uf := false
		for sd in g_u.structs {
			if sd.name == "Child" && sd.using_field_name == "base" do found_uf = true
		}
		testing.expect(t, found_uf, "lifted `using base: Base` must record using_field_name == `base`")
		ev_u := engine.vg_add_node(&g_u, .Event_Init, {0, 0})
		ms_bf := engine.vg_add_node(&g_u, .Make_Struct, {200, 0}, "Flags")
		if mn := engine.vg_find_node(&g_u, ms_bf); mn != nil && len(mn.inputs) >= 2 {
			mn.inputs[0].default_bool = true
			mn.inputs[1].default_u64 = 7
		}
		sf_u := engine.vg_add_node(&g_u, .Set_Variable, {400, 0}, "f")
		br_u := engine.vg_add_node(&g_u, .Branch_If, {600, 0})
		if brn := engine.vg_find_node(&g_u, br_u); brn != nil && len(brn.inputs) > 1 {
			engine.vg_pin_set_bound_expr(&brn.inputs[1], "st.f.active")
		}
		append(&g_u.wires,
			engine.VG_Wire{from_uid = ev_u, from_pin = 0, to_uid = sf_u, to_pin = 0},
			engine.VG_Wire{from_uid = ms_bf, from_pin = 0, to_uid = sf_u, to_pin = 1},
			engine.VG_Wire{from_uid = sf_u, from_pin = 0, to_uid = br_u, to_pin = 0},
		)
		em_u := vs.transpile_graph_to_clean_v2_odin(&g_u, "", context.temp_allocator, "iter23_u")
		testing.expectf(t, strings.contains(em_u, "active = b8(true)") && strings.contains(em_u, "count = u16le(7)") && strings.contains(em_u, "bool(st.f.active)"),
			"bit_field b8/u16le Make_Struct & Quick-Bind must emit explicit b8/u16le/bool casts:\n%s", em_u)

		// Material Studio V2: `\`-continued `#define`, `#define APPLY(tint)` untouched, `#ifdef` inside MaterialUBO preserved
		sh23 := "#version 450\n" +
			"#include \"mat_lib/haati_surface.glsl\"\n" +
			"#define HASH21(p) \\\n" +
			"    fract(sin(dot((p), vec2(12.9898, 78.233))) * 43758.5453)\n" +
			"layout(set = 3, binding = 1) uniform MaterialUBO {\n" +
			"    float tint;\n" +
			"#ifdef EXTRA_GAIN\n" +
			"    float gain;\n" +
			"#endif\n" +
			"} haati_ubo;\n" +
			"#define APPLY(tint) ((tint) * 2.0)\n" +
			"void surface_eval(in HaatiSurfaceInput inp, out HaatiSurfaceOutput o) {\n" +
			"    o.albedo = vec3(APPLY(haati_ubo.tint), HASH21(inp.uv), 0.5);\n" +
			"    o.roughness = 0.5; o.metallic = 0.0; o.emissive = vec3(0.0); o.alpha = 1.0; o.normal_ts = vec3(0.0, 0.0, 1.0);\n" +
			"}\n"
		cat23: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat23)
		mat_studio.glsl_catalog_refresh(&cat23, "assets/shaders/lib", context.allocator)
		mg23, ok_m23, _, _ := mat_studio.mat_v2_lift_glsl_to_graph(sh23, &cat23, "iter23mat", context.allocator)
		defer mat_studio.mat_graph_v2_destroy(&mg23)
		testing.expect(t, ok_m23, "iter23 GLSL shader must lift")
		em_m23, ok_em23, _ := mat_studio.mat_v2_emit_glsl(&mg23, &cat23, context.temp_allocator)
		testing.expectf(t, ok_em23 &&
			strings.contains(em_m23, "#define HASH21(p) \\\n    fract(") &&
			strings.contains(em_m23, "#define APPLY(tint) ((tint) * 2.0)") &&
			!strings.contains(em_m23, "#define APPLY(haati_ubo.tint)") &&
			strings.contains(em_m23, "#ifdef EXTRA_GAIN"),
			"Material Studio V2 must preserve \\-continued #define, macro params, and #ifdef inside MaterialUBO:\n%s", em_m23)
	}
}

@(test)
test_v01_iter24_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Domain 1: Symmetric narrowphase reverse-pass (CSG_Convex vs Sphere) + DOF-locked XPBD/joint effective mass
	{
		w := sdf.sdf_world_create()
		defer sdf.sdf_world_destroy(w)

		// Build a 4x4x4 CSG_Convex box as dynamic body A and a small static Sphere pressing into its +Y face center as body B.
		// Previously reverse_needed omitted `kb == .Sphere`, so vertex-only Pass 1 missed the face center completely!
		planes := [6][4]f32{
			{ 1, 0, 0, 2.0}, {-1, 0, 0, 2.0},
			{ 0, 1, 0, 2.0}, { 0,-1, 0, 2.0},
			{ 0, 0, 1, 2.0}, { 0, 0,-1, 2.0},
		}
		cp := sdf.sdf_convex_proxy_from_planes(planes[:], context.allocator)
		id_cvx := sdf.sdf_add_convex_proxy(w, cp, true, {0, 0, 0}, body_type = .Dynamic)
		id_sph := sdf.sdf_add_sphere(w, {0, 2.20, 0}, 0.35, .Static)
		raw_s := make([dynamic]sdf.SDF_Contact, 0, 16, context.temp_allocator)
		out_s := make([dynamic]sdf.SDF_Contact, 0, 8, context.temp_allocator)
		cnt_ab := sdf.sdf_collide_pair(&w.bodies[id_cvx], &w.bodies[id_sph], 0.02, 8, &raw_s, &out_s)
		testing.expectf(t, cnt_ab > 0 && len(out_s) > 0, "dynamic CSG_Convex vs static Sphere hitting face center must generate contacts (got %d/%d)", cnt_ab, len(out_s))

		// DOF-locked effective mass & angular inverse mass
		id_lock := sdf.sdf_add_box(w, {5, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		bl := &w.bodies[id_lock]
		bl.dof_lock_pos = {true, false, true}
		bl.dof_lock_rot = {true, true, true}
		testing.expectf(t, sdf.sdf_gen_inv_mass(bl, {0, 0, 0}, {1, 0, 0}) == 0.0, "X-locked linear dir must yield 0 generalized inv mass")
		testing.expectf(t, sdf.sdf_gen_inv_mass(bl, {0, 0, 0}, {0, 1, 0}) > 0.0, "unlocked Y linear dir must yield positive inv mass")
		testing.expectf(t, sdf.sdf_ang_inv_mass(bl, {0, 1, 0}) == 0.0, "all-rot-locked body must yield 0 angular inv mass")
		sdf.sdf_body_add_impulse(w, id_lock, {10, 4, 10})
		sdf.sdf_body_add_torque(w, id_lock, {5, 5, 5}, 1.0)
		testing.expectf(t, bl.vel.x == 0 && bl.vel.z == 0 && bl.vel.y > 0 && bl.ang_vel == {},
			"impulse/torque APIs must respect pos/rot DOF locks (vel=%v ang=%v)", bl.vel, bl.ang_vel)
	}

	// 2. Domain 3: Formatter (`(_, _: int)`, `(#no_alias ^int)`, `where ... do`), struct packer multi-line `/* */`,
	//    `plan_extract_procedure` (`for &v` vs `#by_ptr`), single-line/multiline switch fix, and `Maybe(distinct ^int)` + cross-file `#align(16)`
	{
		fmt_src := "package fmt24\n" +
			"f1 :: proc() -> (_, _: int) { return 1, 2 }\n" +
			"f2 :: proc() -> (#no_alias ^int) { return nil }\n" +
			"f3 :: proc($T: typeid) where true, true do return\n"
		out_f, ok_f := odin_fmt.format_odin_source(fmt_src, allocator = context.temp_allocator)
		testing.expectf(t, ok_f &&
			strings.contains(out_f, "(_, _: int)") &&
			strings.contains(out_f, "(#no_alias ^int)") &&
			strings.contains(out_f, "where true, true do return"),
			"formatter must preserve (_, _: int), (#no_alias ^int), and single-line where..do:\n%s", out_f)

		// Struct packer multi-line trailing `/* ... */`
		st_src := "package pack24\nBad :: struct {\n\ta: u8,\n\tb: u64 /* multi-line\n\tcomment */\n}\n"
		reps_pk := intel.compute_struct_layouts_from_source(st_src, nil, context.temp_allocator, "pack24.odin")
		testing.expect(t, len(reps_pk) == 1, "pack24 must find Bad struct")
		if len(reps_pk) == 1 {
			packed_s, ok_pk := intel.build_pack_struct_fields_edit(st_src, reps_pk[0], context.temp_allocator, force_sort = true)
			testing.expectf(t, ok_pk && strings.contains(packed_s, "b: u64, /* multi-line"),
				"struct packer must insert comma before multi-line /* comment:\n%s", packed_s)
		}

		// `plan_extract_procedure`: `for &v` must emit `v: ^Item` (NEVER `#by_ptr v: ^Item`), while `#by_ptr p: Item` keeps `#by_ptr`
		ex_src := "package ex24\nItem :: struct { x: int }\nfoo :: proc(#by_ptr p: Item, items: []Item) {\n\tfor &v in items {\n\t\tv.x += p.x\n\t}\n}\n"
		doc_ex: intel.Document
		testing.expect(t, intel.document_init(&doc_ex, "ex24.odin", context.temp_allocator), "doc_ex init")
		defer intel.document_destroy(&doc_ex, context.temp_allocator)
		_ = intel.document_update(&doc_ex, ex_src, 1)
		s_off := strings.index(ex_src, "v.x += p.x")
		act_ex, ok_ex := intel.plan_extract_procedure(&doc_ex, nil, nil, s_off, s_off + len("v.x += p.x"), "step_item", context.temp_allocator)
		testing.expect(t, ok_ex && len(act_ex.edits) >= 2, "plan_extract_procedure must succeed")
		if ok_ex && len(act_ex.edits) >= 2 {
			ex_res := intel.apply_text_edits(ex_src, act_ex.edits, context.temp_allocator)
			testing.expectf(t, strings.contains(ex_res, "#by_ptr p: Item") && strings.contains(ex_res, "v: ^Item") && !strings.contains(ex_res, "#by_ptr v:"),
				"extract proc must keep #by_ptr on param p and use plain ^Item on for-&v:\n%s", ex_res)
		}

		// Exhaustive-switch quick-fix on BOTH single-line AND multiline switches
		sw_sl := "package sw24\nE :: enum { A, B }\nf :: proc(e: E) {\n\tswitch e { case .A: break }\n}\n"
		doc_sw: intel.Document
		testing.expect(t, intel.document_init(&doc_sw, "sw24.odin", context.temp_allocator), "doc_sw init")
		defer intel.document_destroy(&doc_sw, context.temp_allocator)
		_ = intel.document_update(&doc_sw, sw_sl, 1)
		sw_off := strings.index(sw_sl, "switch e")
		acts_sw := intel.get_code_actions(&doc_sw, nil, nil, sw_off, -1, -1, context.temp_allocator)
		got_sw_sl := false
		for act in acts_sw {
			if act.kind == .Populate_Switch_Cases {
				res_sw := intel.apply_text_edits(sw_sl, act.edits, context.temp_allocator)
				testing.expectf(t, strings.contains(res_sw, "switch e { case .A: break\n\tcase .B:\n\t}"),
					"single-line switch fix must insert cases on new line before '}':\n%s", res_sw)
				got_sw_sl = true
			}
		}
		testing.expect(t, got_sw_sl, "single-line switch code action must fire")
		sw_cs_upd, _, ok_cs_sw := cs.apply_exhaustive_switch_fix(sw_sl, 4, ".B", context.temp_allocator)
		testing.expectf(t, ok_cs_sw && strings.contains(sw_cs_upd, "switch e { case .A: break\n\tcase .B:\n\t}"),
			"code_studio apply_exhaustive_switch_fix must handle single-line switch cleanly:\n%s", sw_cs_upd)

		// `Maybe(distinct ^int)` & `Maybe(PtrAlias)` == 8 bytes
		mb_src := "package mb24\nDPtr :: distinct ^int\nAPtr :: ^int\nHold :: struct {\n\ta: Maybe(DPtr),\n\tb: Maybe(APtr),\n\tc: union { DPtr },\n}\n"
		reps_mb := intel.compute_struct_layouts_from_source(mb_src, nil, context.temp_allocator, "mb24.odin")
		testing.expectf(t, len(reps_mb) == 1 && reps_mb[0].total_size == 24,
			"Maybe(distinct ^int), Maybe(^int alias), and union{distinct ^int} must each be 8B (total 24B, got %d)", len(reps_mb) > 0 ? reps_mb[0].total_size : -1)
	}

	// 3. Domain 2: `slot_read_string`/`slot_write_string_ref`, `bit_set` lower-bound parity, `vg_custom_proc_edit_param`
	//    post-recombine + 3-segment Quick-Bind, `vg_pin_bound_var_name` + param shadowing, `using hdr: BitField` + `.bodin` V3
	//    `using_field_name`, async `Delay_Timer` captures, VM signed `Enum_U8` `Set_Variable.Out`, and Material Studio V2 fixes
	{
		// 3a. `slot_read_string` & `slot_write_string_ref`: ^string vs ^cstring + non-string guard + zero temp UAF
		int_val: i32 = 12345
		bad_slot := hot.Hot_Slot{pin_type = .Int, pass_mode = .By_Reference, ref_ptr = &int_val, byte_size = size_of(i32)}
		testing.expect_value(t, hot.slot_read_string(&bad_slot), "")
		hot.slot_write_string_ref(nil, &bad_slot, "nope")
		testing.expect_value(t, int_val, i32(12345))

		odin_s: string = "init_odin"
		sref_slot := hot.Hot_Slot{pin_type = .String, pass_mode = .By_Reference, ref_ptr = &odin_s, byte_size = u32(size_of(string))}
		testing.expect_value(t, hot.slot_read_string(&sref_slot), "init_odin")
		hot.slot_write_string_ref(nil, &sref_slot, "updated_odin_str")
		free_all(context.temp_allocator)
		testing.expect_value(t, odin_s, "updated_odin_str")
		testing.expect_value(t, hot.slot_read_string(&sref_slot), "updated_odin_str")

		c_s: cstring = "init_c"
		cref_slot := hot.Hot_Slot{pin_type = .String, pass_mode = .By_Reference, ref_ptr = &c_s, byte_size = u32(size_of(cstring))}
		hot.slot_write_string_ref(nil, &cref_slot, "updated_cstr")
		free_all(context.temp_allocator)
		testing.expect_value(t, string(c_s), "updated_cstr")

		p_str_ref := engine.VG_Pin_Def{pin_type = .String, custom_type_name = "string", pass_mode = .By_Reference, is_addressable = true}
		p_cstr_ref := engine.VG_Pin_Def{pin_type = .String, custom_type_name = "", pass_mode = .By_Reference, is_addressable = true}
		ok_mm, _ := engine.vg_can_connect_pins(p_cstr_ref, p_str_ref)
		testing.expect(t, !ok_mm, "vg_can_connect_pins must reject ^cstring -> ^string mismatch")

		// 3b. `bit_set` implicit `{60, 70}` vs explicit `bit_set[PosEnum; u8]`
		mk_slist :: proc(items: []string) -> [dynamic]string {
			out := make([dynamic]string, 0, len(items))
			for it in items do append(&out, strings.clone(it))
			return out
		}
		g_bs: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_bs)
		append(&g_bs.enums, engine.VG_Enum_Decl{
			name           = strings.clone("HiBits"),
			has_bitset     = true,
			bitset_name    = strings.clone("HiBits_Set"),
			variants       = mk_slist({"A", "B"}),
			variant_values = mk_slist({"60", "70"}),
		})
		append(&g_bs.enums, engine.VG_Enum_Decl{
			name                = strings.clone("PosBits"),
			has_bitset          = true,
			bitset_name         = strings.clone("PosBits_Set"),
			bitset_backing_type = strings.clone("u8"),
			variants            = mk_slist({"P1", "P3"}),
			variant_values      = mk_slist({"1", "3"}),
		})
		bi_hi0, ok_hi0 := engine.vg_bitset_enum_bit_index(&g_bs, "HiBits", 60)
		bi_hi1, ok_hi1 := engine.vg_bitset_enum_bit_index(&g_bs, "HiBits", 70)
		testing.expectf(t, ok_hi0 && bi_hi0 == 0 && ok_hi1 && bi_hi1 == 10, "implicit bit_set[HiBits] must map 60->0, 70->10 (got %d, %d)", bi_hi0, bi_hi1)
		bi_p1, ok_p1 := engine.vg_bitset_enum_bit_index(&g_bs, "PosBits_Set", 1)
		bi_p3, ok_p3 := engine.vg_bitset_enum_bit_index(&g_bs, "PosBits_Set", 3)
		testing.expectf(t, ok_p1 && bi_p1 == 1 && ok_p3 && bi_p3 == 3, "explicit bit_set[PosBits; u8] must map 1->1, 3->3 (got %d, %d)", bi_p1, bi_p3)
		em_bs := vs.transpile_graph_to_clean_v2_odin(&g_bs, "", context.temp_allocator, "iter24_bs")
		testing.expectf(t, strings.contains(em_bs, "HiBits_Set :: bit_set[HiBits]") && strings.contains(em_bs, "PosBits_Set :: bit_set[PosBits; u8]"),
			"HiBits must emit implicit bit_set[HiBits] and PosBits explicit bit_set[PosBits; u8]:\n%s", em_bs)

		// 3c. `vg_pin_bound_var_name` prefix guard + `using hdr: BitField` + `.bodin` V3 `using_field_name` round-trip
		g_bf: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_bf)
		src_bf := "package bf24\nHdr :: bit_field u32 {\n\tflag: b8 | 1,\n\tval: u16 | 15,\n}\nPkt :: struct {\n\tusing hdr: Hdr,\n\ttag: i32,\n}\nState :: struct {\n\thp: i32,\n\tpkt: Pkt,\n}\n"
		_, ok_lbf := engine.vg_lift_odin_source_to_graph(&g_bf, src_bf, "bf24", context.temp_allocator)
		testing.expect(t, ok_lbf, "bf24 lift must succeed")
		_, ok_bogus := engine.vg_pin_bound_var_name(&g_bf, "other.hp")
		testing.expect(t, !ok_bogus, "vg_pin_bound_var_name must not strip arbitrary prefix `other.` to match State.hp")
		_, ok_st := engine.vg_pin_bound_var_name(&g_bf, "st.hp")
		testing.expect(t, ok_st, "vg_pin_bound_var_name must match st.hp")

		// `.bodin` V3 round-trip preserves `using_field_name == "hdr"`
		b3_bytes := engine.vg_serialize_bodin_v3(&g_bf, {}, 1.0, 0, context.temp_allocator)
		g_bf2: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_bf2)
		_, _, _, ok_b3 := engine.vg_parse_bodin_v3(&g_bf2, b3_bytes)
		testing.expect(t, ok_b3, "bodin v3 round-trip must succeed")
		got_hdr_uf := false
		for sd in g_bf2.structs {
			if sd.name == "Pkt" && sd.using_field_name == "hdr" do got_hdr_uf = true
		}
		testing.expect(t, got_hdr_uf, "bodin v3 must preserve struct using_field_name == `hdr`")

		// `Make_Struct(Pkt)` emits `hdr = Hdr{flag = b8(true), val = ...}`
		ev_bf := engine.vg_add_node(&g_bf, .Event_Init, {0, 0})
		ms_pkt := engine.vg_add_node(&g_bf, .Make_Struct, {200, 0}, "Pkt")
		if mn := engine.vg_find_node(&g_bf, ms_pkt); mn != nil && len(mn.inputs) >= 3 {
			mn.inputs[0].default_bool = true
			mn.inputs[1].default_u64 = 9
			mn.inputs[2].default_int = 42
		}
		sp_pkt := engine.vg_add_node(&g_bf, .Set_Variable, {400, 0}, "pkt")
		append(&g_bf.wires,
			engine.VG_Wire{from_uid = ev_bf, from_pin = 0, to_uid = sp_pkt, to_pin = 0},
			engine.VG_Wire{from_uid = ms_pkt, from_pin = 0, to_uid = sp_pkt, to_pin = 1},
		)
		em_bf := vs.transpile_graph_to_clean_v2_odin(&g_bf, "", context.temp_allocator, "bf24")
		testing.expectf(t, strings.contains(em_bf, "hdr = Hdr{flag = b8(true), val = 9}"),
			"Make_Struct for struct with `using hdr: BitField` must emit nested BitField literal:\n%s", em_bf)

		// 3d. Async `Delay_Timer` captures: chained Delay1->Delay2->Delay1.Elapsed + 0-var `st` param + `dt` param (no redecl)
		g_dc: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_dc)
		cp_u := engine.vg_add_node(&g_dc, .Custom_Proc_Entry, {0, 0}, "RunSeq")
		_ = engine.vg_custom_proc_add_param(&g_dc, cp_u, "st", .Int)
		_ = engine.vg_custom_proc_add_param(&g_dc, cp_u, "dt", .Float)
		d1_u := engine.vg_add_node(&g_dc, .Delay_Timer, {200, 0})
		d2_u := engine.vg_add_node(&g_dc, .Delay_Timer, {400, 0})
		pr_u := engine.vg_add_node(&g_dc, .Print_String, {600, 0})
		if pn := engine.vg_find_node(&g_dc, pr_u); pn != nil {
			pn.owner_proc = strings.clone("RunSeq")
			if len(pn.inputs) > 1 do engine.vg_pin_set_bound_expr(&pn.inputs[1], "st")
			if len(pn.inputs) > 4 do engine.vg_pin_set_bound_expr(&pn.inputs[4], "dt")
		}
		if dn1 := engine.vg_find_node(&g_dc, d1_u); dn1 != nil { dn1.owner_proc = strings.clone("RunSeq") }
		if dn2 := engine.vg_find_node(&g_dc, d2_u); dn2 != nil { dn2.owner_proc = strings.clone("RunSeq") }
		append(&g_dc.wires,
			engine.VG_Wire{from_uid = cp_u, from_pin = 1, to_uid = d1_u, to_pin = 0},
			engine.VG_Wire{from_uid = d1_u, from_pin = 1, to_uid = d2_u, to_pin = 0},
			engine.VG_Wire{from_uid = d2_u, from_pin = 1, to_uid = pr_u, to_pin = 0},
			engine.VG_Wire{from_uid = d1_u, from_pin = 2, to_uid = pr_u, to_pin = 2},
		)
		em_dc := vs.transpile_graph_to_clean_v2_odin(&g_dc, "", context.temp_allocator, "dc24")
		testing.expectf(t, strings.contains(em_dc, "st: ^State, self: hot.Hot_Entity, st_1: i32, dt: f32") &&
			strings.contains(em_dc, "= st_1\n") &&
			strings.contains(em_dc, "st_1 := st._delay_cap_") &&
			strings.contains(em_dc, "res_2_2 := f32(1)") &&
			strings.contains(em_dc, "after_delay_3 :: proc(st: ^State)") &&
			!strings.contains(em_dc, "dt: f32) {\n\tdt :="),
			"0-var Delay_Timer with `st`/`dt` params and chained Delay1.Elapsed must compile cleanly:\n%s", em_dc)

		// 3e. Material Studio V2: Allman `{` UBO + `#ifdef`/`#else` duplicate + `bool`/`int` float-packing + dynamic `out_surf.unlit` + `#define` dep
		sh24 := "#version 450\n" +
			"#include \"mat_lib/haati_surface.glsl\"\n" +
			"#ifdef MODE_A\n" +
			"#define GAIN_EXPR(x) \\\n" +
			"    ((x) * 2.0)\n" +
			"#endif\n" +
			"layout(set = 3, binding = 1) uniform MaterialUBO\n" +
			"{\n" +
			"#ifdef USE_ALT\n" +
			"    bool flag;\n" +
			"    int steps;\n" +
			"#else\n" +
			"    bool flag;\n" +
			"    int steps;\n" +
			"#endif\n" +
			"} haati_ubo;\n" +
			"void surface_eval(in HaatiSurfaceInput inp, out HaatiSurfaceOutput out_surf) {\n" +
			"    #define LOCAL_MUL(v) \\\n" +
			"        ((v) * 0.5)\n" +
			"    out_surf.unlit = haati_ubo.flag;\n" +
			"    out_surf.albedo = vec3(LOCAL_MUL(float(haati_ubo.steps)));\n" +
			"    out_surf.roughness = 0.5; out_surf.metallic = 0.0; out_surf.emissive = vec3(0.0); out_surf.alpha = 1.0; out_surf.normal_ts = vec3(0.0, 0.0, 1.0);\n" +
			"}\n"
		cat24: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat24)
		mat_studio.glsl_catalog_refresh(&cat24, "assets/shaders/lib", context.allocator)
		mg24, ok_m24, _, _ := mat_studio.mat_v2_lift_glsl_to_graph(sh24, &cat24, "iter24mat", context.allocator)
		defer mat_studio.mat_graph_v2_destroy(&mg24)
		testing.expect(t, ok_m24, "iter24 GLSL shader must lift")
		testing.expectf(t, strings.contains(mg24.preamble_glsl, "#define GAIN_EXPR(x)"),
			"\\-continued #define inside #ifdef must stay in preamble_glsl:\n%s", mg24.preamble_glsl)
		em_m24, ok_em24, _ := mat_studio.mat_v2_emit_glsl(&mg24, &cat24, context.temp_allocator)
		testing.expectf(t, ok_em24 &&
			!strings.contains(em_m24, "MaterialUBO {\n{") &&
			strings.contains(em_m24, "float flag; // @type(bool)") &&
			strings.contains(em_m24, "float steps; // @type(int)") &&
			!strings.contains(em_m24, "flag_2") &&
			strings.contains(em_m24, "out_surf.unlit = (haati_ubo.flag >= 0.5);"),
			"Material Studio V2 must normalize Allman UBO, float-pack bool/int, avoid duplicate #ifdef/#else fields, and keep dynamic out_surf.unlit:\n%s", em_m24)
	}

	// 4. Domain 4: Hub startup guard on `hot_async_write_file` & `project_settings_set_field_override`
	{
		orig_cwd, _ := os.get_working_directory(context.temp_allocator)
		engine.enter_project_hub_startup_mode()
		defer {
			engine.project_roots_shutdown()
			if orig_cwd != "" do _ = os.set_working_directory(orig_cwd)
		}
		payload_x := [1]u8{'x'}
		testing.expect(t, !engine.hot_async_write_file("haati/tests/fixtures/_hub_blocked.tmp", payload_x[:]),
			"hot_async_write_file must refuse writes during Project Hub startup")
		Dummy_Cfg :: struct { gain: f32 }
		dcfg := Dummy_Cfg{gain = 2.0}
		testing.expect(t, !engine.project_settings_set_field_override("_iter24_hub_test", "gain", true, &dcfg, typeid_of(Dummy_Cfg)),
			"project_settings_set_field_override must refuse writes during Project Hub startup without mutating state")
		testing.expect(t, !engine.project_settings_has_field_override("_iter24_hub_test", "gain"),
			"rejected project_settings_set_field_override must not leave in-memory override")
	}
}

// 39. Loop 25 regression suite: rotated plane AABB, asymmetric warped bound radius,
//     type-checked `slot_ref_*` + `slot_read_cstr_temp`, `hot.intern_cstr` + `hot.persist_slice`,
//     custom proc `st` param, `&st.` rename, `Gameplay_Tag` param parse, non-first/multi `using` layout,
//     formatter `odinfmt: disable` same-line & return-comment, exhaustive switch commas/comments,
//     Extract Procedure `or_break`/switch-`continue`/partial-expr rejection, recursive local rename,
//     SIMD `matrix[R, C]T` layout, scope-aware promote-to-library, and TLV prefab map/omitempty/union diff.
@(test)
test_v01_iter25_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Domain 1: Rotated `.Plane` world AABB + warped AABB corner bound radius
	{
		// 90° around Z rotates local +Y normal to -X normal -> X axis clamped, Y/Z remain [-huge, +huge]
		p_body := sdf.SDF_Body{
			active = true,
			pos    = {2.0, 0.0, 0.0},
			rot    = quaternion(w = math.cos(f32(math.PI * 0.25)), x = 0, y = 0, z = math.sin(f32(math.PI * 0.25))),
			shape  = sdf.SDF_Shape{kind = .Plane, plane_normal = {0, 1, 0}, plane_dist = 0.0},
		}
		sdf.sdf_update_body_world_aabb(&p_body)
		testing.expectf(t, p_body.world_aabb_max.y > 1000.0 && p_body.world_aabb_min.x > 1.9 && p_body.world_aabb_min.x < 2.0,
			"90deg rotated plane must clamp rotated -X axis (min.x=%.3f) and keep Y huge (max.y=%.1f)", p_body.world_aabb_min.x, p_body.world_aabb_max.y)

		// 45° tilted plane must leave all 3 axes unbounded [-huge, +huge]
		tilt := p_body
		tilt.rot = quaternion(w = math.cos(f32(math.PI * 0.125)), x = 0, y = 0, z = math.sin(f32(math.PI * 0.125)))
		sdf.sdf_update_body_world_aabb(&tilt)
		testing.expect(t, tilt.world_aabb_max.y > 1000.0 && tilt.world_aabb_min.y < -1000.0,
			"tilted 45deg plane must not clamp world_aabb_max.y")

		// Asymmetric warped AABB `min={-3, 0, 0}, max={0, 4, 0}` has corner `(-3, 4, 0)` at radius 5.0 (not 4.0)
		bw_list: sdf.SDF_Bend_Warp_List
		bw_list.count = 1
		wa := sdf.SDF_Body{active = true, pos = {0, 0, 0}, shape = sdf.SDF_Shape{kind = .Box, half_extents = {1, 1, 1}, local_aabb_min = {-3, 0, 0}, local_aabb_max = {0, 4, 0}, bend_warps = &bw_list}}
		wb := sdf.SDF_Body{active = true, pos = {5.5, 0, 0}, shape = sdf.SDF_Shape{kind = .Sphere, radius = 0.6}}
		testing.expect(t, sdf.sdf_pair_is_near(&wa, &wb, 0.0),
			"sdf_pair_is_near must use exact warped AABB corner bound radius (5.0 + 0.6 >= 5.5)")
	}

	// 2. Domain 2: Type-checked `slot_ref_*`, `slot_read_cstr_temp`, `intern_cstr`/`persist_slice`, `st` param, `&st.` rename, `Gameplay_Tag`, multi/non-first `using`
	{
		bval := true
		s_bool := hot.Hot_Slot{pin_type = .Bool, pass_mode = .By_Reference, ref_ptr = &bval, val_f32 = 3.25}
		testing.expect(t, hot.slot_ref_f32(&s_bool) == &s_bool.val_f32,
			"slot_ref_f32 must NOT type-pun a .Bool ref_ptr into ^f32")
		testing.expect(t, hot.slot_ref_f32(nil) == nil, "slot_ref_f32(nil) must return nil")

		Dummy_S :: struct { a: i64, b: i64 }
		s_small := hot.Hot_Slot{pin_type = .Struct_Val, pass_mode = .By_Reference, ref_ptr = &bval, byte_size = 1}
		testing.expect(t, hot.slot_ref_struct_typed(&s_small, Dummy_S, "Dummy_S") == nil,
			"slot_ref_struct_typed must reject byte_size mismatch")

		long_s := strings.repeat("Z", 80, context.temp_allocator)
		s_str_ref := hot.Hot_Slot{pin_type = .String, pass_mode = .By_Reference, ref_ptr = &long_s, byte_size = u32(size_of(string))}
		cs_ref := hot.slot_read_cstr_temp(nil, &s_str_ref)
		testing.expect_value(t, string(cs_ref), long_s)
		s_long_val: hot.Hot_Slot
		hot.slot_write_string(&s_long_val, long_s)
		cs_val := hot.slot_read_cstr_temp(nil, &s_long_val)
		testing.expect_value(t, string(cs_val), long_s)

		// Transpiler: `string` -> persistent `cstring` var uses `hot.intern_cstr`, `Make_Array` -> `.Slice` var uses `hot.persist_slice`, `st` custom proc param not shadowed by `^State`
		g25: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g25)
		g25.name = strings.clone("iter25_vs")
		append(&g25.variables,
			engine.VG_Var_Decl{name = strings.clone("label"),   pin_type = .String},
			engine.VG_Var_Decl{name = strings.clone("src_str"), pin_type = .String, custom_type_name = strings.clone("string")},
			engine.VG_Var_Decl{name = strings.clone("nums"),    pin_type = .Float,  container_kind = .Slice},
		)

		ev_i := engine.vg_add_node(&g25, .Event_Init, {0, 0})
		get_s := engine.vg_add_node(&g25, .Get_Variable, {0, 100})
		if gn := engine.vg_find_node(&g25, get_s); gn != nil {
			delete(gn.var_name)
			gn.var_name = strings.clone("src_str")
			if len(gn.outputs) > 0 {
				delete(gn.outputs[0].custom_type_name)
				gn.outputs[0].custom_type_name = strings.clone("string")
			}
		}
		set_c := engine.vg_add_node(&g25, .Set_Variable, {200, 0})
		if sn := engine.vg_find_node(&g25, set_c); sn != nil {
			delete(sn.var_name)
			sn.var_name = strings.clone("label")
			if len(sn.inputs) > 1 do sn.inputs[1].pin_type = .String
		}
		mk_a := engine.vg_add_node(&g25, .Make_Array, {200, 150})
		if mn := engine.vg_find_node(&g25, mk_a); mn != nil {
			delete(mn.target_var_or_type)
			mn.target_var_or_type = strings.clone("f32")
			if len(mn.inputs) > 0 do mn.inputs[0].default_f32 = 4.0
		}
		set_sl := engine.vg_add_node(&g25, .Set_Variable, {400, 0})
		if sn2 := engine.vg_find_node(&g25, set_sl); sn2 != nil {
			delete(sn2.var_name)
			sn2.var_name = strings.clone("nums")
			if len(sn2.inputs) > 1 {
				sn2.inputs[1].pin_type = .Float
				sn2.inputs[1].container_kind = .Slice
			}
		}
		append(&g25.wires,
			engine.VG_Wire{from_uid = ev_i, from_pin = 0, to_uid = set_c, to_pin = 0},
			engine.VG_Wire{from_uid = get_s, from_pin = 0, to_uid = set_c, to_pin = 1},
			engine.VG_Wire{from_uid = set_c, from_pin = 0, to_uid = set_sl, to_pin = 0},
			engine.VG_Wire{from_uid = mk_a, from_pin = 0, to_uid = set_sl, to_pin = 1},
		)

		// Pure custom proc with user param named `st: f32` (does NOT access blueprint State)
		cp_st := engine.vg_add_node(&g25, .Custom_Proc_Entry, {0, 300}, "DoubleSt")
		if cn := engine.vg_find_node(&g25, cp_st); cn != nil {
			cn.is_pure = true
			cn.code_authored = true
			cn.lifted_no_state_param = true
			delete(cn.owner_proc)
			cn.owner_proc = strings.clone("DoubleSt")
		}
		_ = engine.vg_custom_proc_add_param(&g25, cp_st, "st", .Float)
		ret_st := engine.vg_add_node(&g25, .Proc_Return, {200, 300}, "DoubleSt")
		if rn := engine.vg_find_node(&g25, ret_st); rn != nil {
			delete(rn.owner_proc)
			rn.owner_proc = strings.clone("DoubleSt")
			for &ip in rn.inputs {
				if ip.pin_type != .Exec {
					ip.pin_type = .Float
					engine.vg_pin_set_bound_expr(&ip, "st")
					break
				}
			}
		}

		em25 := vs.transpile_graph_to_clean_v2_odin(&g25, "", context.temp_allocator, "iter25")
		testing.expectf(t, strings.contains(em25, "st.label = hot.intern_cstr(st.src_str)"),
			"assigning string to persistent cstring State var must use hot.intern_cstr:\n%s", em25)
		testing.expectf(t, strings.contains(em25, "st.nums = hot.persist_slice(\"__slice_nums\", []f32{"),
			"assigning Make_Array literal to .Slice State var must use hot.persist_slice:\n%s", em25)
		testing.expectf(t, strings.contains(em25, "DoubleSt :: proc(st: f32) -> (result: f32)") &&
			strings.contains(em25, "\treturn st\n") &&
			!strings.contains(em25, "DoubleSt :: proc(st: ^State"),
			"custom proc with user param `st: f32` must not inject bogus `st: ^State`:\n%s", em25)

		// `vg_parse_param_decl` Gameplay_Tag + `&st.` rename
		_, gpt, _, _, _, gok := engine.vg_parse_param_decl("tag: hot.Hot_Gameplay_Tag", &g25, context.temp_allocator)
		testing.expect(t, gok && gpt == .Gameplay_Tag, "vg_parse_param_decl must map hot.Hot_Gameplay_Tag to .Gameplay_Tag")
		if sn := engine.vg_find_node(&g25, set_c); sn != nil && len(sn.inputs) > 1 {
			engine.vg_pin_set_bound_expr(&sn.inputs[1], "&st.src_str")
			testing.expect(t, engine.vg_rename_variable(&g25, 1, "renamed_str"), "rename var must succeed")
			testing.expect_value(t, sn.inputs[1].bound_expr, "&st.renamed_str")
		}

		// Non-first & multiple `using` structs compute exact native Odin byte offsets
		src_multi_u := "package m25\n" +
			"BaseA :: struct { a: i64 }\n" +
			"BaseB :: struct { b: f32 }\n" +
			"Derived :: struct {\n" +
			"\tprefix: u32,\n" +
			"\tusing ba: BaseA,\n" +
			"\tusing bb: BaseB,\n" +
			"}\n"
		g_mu: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_mu)
		_, ok_mu := engine.vg_lift_odin_source_to_graph(&g_mu, src_multi_u, "m25")
		testing.expect(t, ok_mu, "multi-using struct must lift")
		fl_mu, sz_mu, al_mu := engine.vg_struct_layout(&g_mu, "Derived", context.temp_allocator)
		testing.expectf(t, len(fl_mu) == 3 && fl_mu[0].offset == 0 && fl_mu[1].offset == 8 && fl_mu[2].offset == 16 && sz_mu == 24 && al_mu == 8,
			"non-first & multi using struct layout must match Odin ABI (off=[0,8,16] sz=24 al=8), got len=%d sz=%d al=%d", len(fl_mu), sz_mu, al_mu)
	}

	// 3. Domain 3: Formatter disable-end-line & return comment, exhaustive switch matrix/comment,
	//    Extract Procedure control-flow/boundary, recursive local rename, matrix ABI layout,
	//    scope-aware promote-to-library, and TLV prefab map/omitempty/union diff
	{
		// 3a. Formatter `// odinfmt: enable` on decl line & single unnamed return comment
		dis_src := "package fmt25\n// odinfmt: disable\nA :: 1\nB :: 2 // odinfmt: enable\n"
		fmt_dis, ok_dis := odin_fmt.format_odin_source(dis_src, odin_fmt.DEFAULT_FORMAT_CONFIG, "dis25.odin", context.temp_allocator)
		testing.expectf(t, ok_dis && strings.count(fmt_dis, "A :: 1") == 1 && strings.count(fmt_dis, "B :: 2") == 1,
			"odinfmt: disable..enable sharing decl line must not duplicate region:\n%s", fmt_dis)

		ret_cmt := "package fmt25\nfoo :: proc() -> /* returns status */ int {\n\treturn 0\n}\n"
		fmt_rc, ok_rc := odin_fmt.format_odin_source(ret_cmt, odin_fmt.DEFAULT_FORMAT_CONFIG, "rc25.odin", context.temp_allocator)
		testing.expectf(t, ok_rc && strings.contains(fmt_rc, "/* returns status */"),
			"single unnamed return type comment must survive formatting:\n%s", fmt_rc)

		// 3b. Exhaustive switch fix with `matrix[4, 4]f32` + `} // }` closing line
		sw_mat := "package sw25\nVal :: union { int, matrix[4, 4]f32 }\nf :: proc(v: Val) {\n\tswitch x in v {\n\tcase int:\n\t} // }\n}\n"
		csv_m, _, close_m, ok_m := cs.build_exhaustive_switch_fix(sw_mat, 4, context.temp_allocator)
		testing.expect(t, ok_m, "build_exhaustive_switch_fix must detect missing matrix[4, 4]f32 variant")
		upd_m, _, ok_am := cs.apply_exhaustive_switch_fix(sw_mat, close_m, csv_m, context.temp_allocator)
		testing.expectf(t, ok_am && strings.contains(upd_m, "case matrix[4, 4]f32:") && !strings.contains(upd_m, "case matrix[4:"),
			"exhaustive switch fix must preserve comma inside matrix[4, 4]f32 and ignore comment }:\n%s", upd_m)

		// 3c. Extract Procedure rejects `or_break`, `continue` inside switch-in-for, and expression slice `a + b`
		ext_src := "package ext25\nget :: proc() -> (int, bool) { return 1, true }\nf :: proc(a, b: int) {\n\tfor i in 0..<4 {\n\t\tv := get() or_break\n\t\t_ = v\n\t\tswitch i {\n\t\tcase 1: continue\n\t\t}\n\t}\n\tx := a + b\n\t_ = x\n}\n"
		doc_e: intel.Document
		intel.document_init(&doc_e, "ext25.odin")
		defer intel.document_destroy(&doc_e)
		intel.document_update(&doc_e, ext_src, 1)
		s_ob := strings.index(ext_src, "v := get() or_break")
		_, ok_ob := intel.plan_extract_procedure(&doc_e, nil, nil, s_ob, s_ob + len("v := get() or_break"), "bad_ob", context.temp_allocator)
		testing.expect(t, !ok_ob, "plan_extract_procedure must reject or_break escaping outer loop")
		s_sc := strings.index(ext_src, "switch i {")
		e_sc := strings.index(ext_src[s_sc:], "\n\t}\n\tx :=") + s_sc
		_, ok_sc := intel.plan_extract_procedure(&doc_e, nil, nil, s_sc, e_sc, "bad_sc", context.temp_allocator)
		testing.expect(t, !ok_sc, "plan_extract_procedure must reject continue inside selected switch targeting outer for")
		s_ab := strings.index(ext_src, "a + b")
		_, ok_ab := intel.plan_extract_procedure(&doc_e, nil, nil, s_ab, s_ab + len("a + b"), "bad_ab", context.temp_allocator)
		testing.expect(t, !ok_ab, "plan_extract_procedure must reject partial expression selection `a + b`")

		// 3d. Local rename renames recursive local constant proc
		rec_src := "package ren25\nouter :: proc() {\n\trec :: proc(n: int) { if n > 0 do rec(n - 1) }\n\trec(3)\n}\n"
		doc_r: intel.Document
		intel.document_init(&doc_r, "ren25.odin")
		defer intel.document_destroy(&doc_r)
		intel.document_update(&doc_r, rec_src, 1)
		off_rec := strings.index(rec_src, "rec ::")
		rplan, r_ok := intel.plan_workspace_rename(&doc_r, nil, nil, off_rec, "step", nil, nil, context.temp_allocator)
		testing.expectf(t, r_ok && rplan.total_edits == 3,
			"renaming local recursive proc `rec` must update decl, recursive call, and outer call (got %d edits)", rplan.total_edits)

		// 3e. SIMD `matrix[4, 4]f32` alignment (16B) and optimal field packing
		mat_st := "package mat25\nNode :: struct {\n\tid: u64,\n\tm: matrix[4, 4]f32,\n\tb: u8,\n}\n"
		reps_m := intel.compute_struct_layouts_from_source(mat_st, nil, context.temp_allocator, "mat25.odin")
		testing.expectf(t, len(reps_m) == 1 && reps_m[0].total_size == 96 && reps_m[0].alignment == 16 && reps_m[0].optimal_reordered_size == 80,
			"Node with matrix[4,4]f32 must report size=96 align=16 optimal=80 (got sz=%d al=%d opt=%d)",
			len(reps_m) > 0 ? reps_m[0].total_size : -1, len(reps_m) > 0 ? reps_m[0].alignment : -1, len(reps_m) > 0 ? reps_m[0].optimal_reordered_size : -1)

		// 3f. Promote to library strips unshadowed param type `^combat.Combat` -> `^Combat` while preserving shadowed body `combat.hp`
		prom_src := "package game\nimport \"project:combat\"\ncalc :: proc(combat: ^combat.Combat) -> f32 {\n\treturn combat.hp\n}\n"
		prom_res := cs.compute_promote_proc_to_library(prom_src, "calc", "project:combat", "package combat\n", "combat", context.temp_allocator)
		testing.expectf(t, prom_res.ok && strings.contains(prom_res.updated_lib, "calc :: proc(combat: ^Combat)") && strings.contains(prom_res.updated_lib, "return combat.hp"),
			"promote_proc_to_library must strip unshadowed `^combat.Combat` and preserve shadowed `combat.hp`:\n%s", prom_res.updated_lib)

		// 3g. TLV prefab diff handles deleted map entries & cleared `omitempty` fields
		Diff_Comp :: struct {
			label:  string         `json:"label,omitempty"`,
			scores: map[string]f32 `json:"scores"`,
		}
		base_c := Diff_Comp{label = "orig", scores = make(map[string]f32, 2, context.temp_allocator)}
		base_c.scores["a"] = 1.0
		base_c.scores["b"] = 2.0
		work_c := Diff_Comp{label = "", scores = make(map[string]f32, 1, context.temp_allocator)}
		work_c.scores["b"] = 2.0
		btlv, ok_b := engine.tlv_encode_any(&base_c, typeid_of(Diff_Comp), context.temp_allocator)
		wtlv, ok_w := engine.tlv_encode_any(&work_c, typeid_of(Diff_Comp), context.temp_allocator)
		testing.expect(t, ok_b && ok_w, "Diff_Comp TLV encode must succeed")
		ovs := make([dynamic]engine.Override, 0, 4, context.temp_allocator)
		defer {
			for &ov in ovs {
				delete(ov.property_path)
				delete(ov.value)
			}
		}
		engine.tlv_diff_objects_typed(btlv, wtlv, "", engine.PPtr{local_id = 1}, &ovs, typeid_of(Diff_Comp))
		patched := btlv
		for ov in ovs {
			np, pok := engine.tlv_obj_set_path(patched, ov.property_path, ov.value, context.temp_allocator)
			testing.expect(t, pok, "tlv_obj_set_path must apply override")
			patched = np
		}
		decoded: Diff_Comp
		testing.expect(t, engine.tlv_decode_into(patched, &decoded, typeid_of(Diff_Comp), context.temp_allocator),
			"patched Diff_Comp TLV must decode cleanly")
		testing.expect_value(t, decoded.label, "")
		testing.expect(t, !("a" in decoded.scores) && decoded.scores["b"] == 2.0 && len(decoded.scores) == 1,
			"deleted map key `a` must not resurrect after TLV prefab diff + patch")
	}
}

// 27. Iteration 26 regression coverage: fixed-array bit_field transpiling (`[3]u8`/`[5]u8`),
//     `[3]u8` struct ABI layout & 3-byte Make/Break eval, VM `Call_Hot_Proc` output register cap,
//     `@(private="file")` rename isolation across sibling files, `tlv_reset_live_field_to_zero`,
//     and File Explorer out-of-root bookmark rejection.
@(test)
test_v01_iter26_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	// 1. Domain 2: Fixed-array bit_field transpiling + `[3]u8` struct layout & 3-byte eval
	{
		src_bf := `package game
Packed_RGB :: bit_field [3]u8 {
	r: u8 | 8,
	g: u8 | 8,
	b: u8 | 8,
}
Wide_Flags :: bit_field [5]u8 {
	lo: u32 | 32,
	hi: u8  | 8,
}
Tint :: struct {
	rgb:   [3]u8,
	alpha: u8,
	power: f32,
}
`
		g: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g)
		_, ok_l := engine.vg_lift_odin_source_to_graph(&g, src_bf, "iter26_bf")
		testing.expect(t, ok_l, "iter26_bf source must lift cleanly")
		emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "iter26_bf")
		testing.expectf(t, strings.contains(emitted, "Packed_RGB :: bit_field [3]u8"),
			"transpiler must preserve fixed-array bit_field [3]u8 backing type:\n%s", emitted)
		testing.expectf(t, strings.contains(emitted, "Wide_Flags :: bit_field [5]u8"),
			"transpiler must preserve fixed-array bit_field [5]u8 backing type:\n%s", emitted)

		fl, sz, al := engine.vg_struct_layout(&g, "Tint", context.temp_allocator)
		testing.expectf(t, len(fl) == 3 && fl[0].offset == 0 && fl[0].size == 3 && fl[1].offset == 3 && fl[1].size == 1 && fl[2].offset == 4 && sz == 8 && al == 4,
			"Tint struct with [3]u8 must have off=[0,3,4] sz=8 al=4 (got len=%d sz=%d al=%d)", len(fl), sz, al)

		// Exercise Make_Struct -> Break_Struct with `[3]u8` + adjacent `u8` + `f32`: must NOT clobber alpha/power!
		mk_uid  := engine.vg_add_node(&g, .Make_Struct,  {0, 0},   "Tint")
		brk_uid := engine.vg_add_node(&g, .Break_Struct, {200, 0}, "Tint")
		mk  := engine.vg_find_node(&g, mk_uid)
		brk := engine.vg_find_node(&g, brk_uid)
		testing.expect(t, mk != nil && brk != nil && len(mk.inputs) >= 3 && len(brk.outputs) >= 3, "Make/Break Tint nodes must build fields")
		if mk != nil && brk != nil && len(mk.inputs) >= 3 && len(brk.outputs) >= 3 {
			mk.inputs[0].default_vec3 = {12, 34, 56}
			mk.inputs[1].default_int  = 200
			mk.inputs[2].default_f32  = 3.5
			append(&g.variables,
				engine.VG_Var_Decl{name = strings.clone("out_rgb"), pin_type = .Vec3},
				engine.VG_Var_Decl{name = strings.clone("out_a"),   pin_type = .U8},
				engine.VG_Var_Decl{name = strings.clone("out_p"),   pin_type = .Float},
			)
			ev_uid := engine.vg_add_node(&g, .Event_Init,   {0, -100})
			s1_uid := engine.vg_add_node(&g, .Set_Variable, {100, -100}, "out_rgb")
			s2_uid := engine.vg_add_node(&g, .Set_Variable, {200, -100}, "out_a")
			s3_uid := engine.vg_add_node(&g, .Set_Variable, {300, -100}, "out_p")
			append(&g.wires,
				engine.VG_Wire{from_uid = mk_uid,  from_pin = 0, to_uid = brk_uid, to_pin = 0},
				engine.VG_Wire{from_uid = ev_uid,  from_pin = 0, to_uid = s1_uid,  to_pin = 0},
				engine.VG_Wire{from_uid = s1_uid,  from_pin = 0, to_uid = s2_uid,  to_pin = 0},
				engine.VG_Wire{from_uid = s2_uid,  from_pin = 0, to_uid = s3_uid,  to_pin = 0},
				engine.VG_Wire{from_uid = brk_uid, from_pin = 0, to_uid = s1_uid,  to_pin = 1},
				engine.VG_Wire{from_uid = brk_uid, from_pin = 1, to_uid = s2_uid,  to_pin = 1},
				engine.VG_Wire{from_uid = brk_uid, from_pin = 2, to_uid = s3_uid,  to_pin = 1},
			)
			bb: engine.VG_Runtime_Blackboard
			defer engine.vg_destroy_blackboard(&bb)
			engine.vg_eval_event_live(&g, &bb, {}, 0.016, .Event_Init)
			testing.expectf(t, bb.slots[0].val_vec3 == {12, 34, 56} && bb.slots[1].val_u8 == 200 && abs(bb.slots[2].val_f32 - 3.5) < 1e-4,
				"Tint [3]u8 Make/Break must preserve rgb={12,34,56} alpha=200 power=3.5 (got rgb=%v a=%d p=%f)",
				bb.slots[0].val_vec3, bb.slots[1].val_u8, bb.slots[2].val_f32)
		}
	}

	// 2. Domain 3: `@(private="file")` semantic rename MUST NOT touch unrelated sibling file's `@(private="file")`
	{
		src_a := "package p26\n@(private=\"file\")\n_helper :: proc() -> int { return 1 }\na_main :: proc() -> int { return _helper() }\n"
		src_b := "package p26\n@(private=\"file\")\n_helper :: proc() -> int { return 2 }\nb_main :: proc() -> int { return _helper() }\n"
		doc_a, doc_b: intel.Document
		intel.document_init(&doc_a, "p26_dir/file_a.odin")
		intel.document_init(&doc_b, "p26_dir/file_b.odin")
		defer intel.document_destroy(&doc_a)
		defer intel.document_destroy(&doc_b)
		intel.document_update(&doc_a, src_a, 1)
		intel.document_update(&doc_b, src_b, 1)
		open_docs := [2]^intel.Document{&doc_a, &doc_b}
		off_h := strings.index(src_a, "_helper ::")
		rplan, r_ok := intel.plan_workspace_rename(&doc_a, nil, nil, off_h, "_compute", open_docs[:], nil, context.temp_allocator)
		has_file_a := false
		has_file_b := false
		for fp in rplan.edits_by_file {
			if strings.has_suffix(fp, "file_a.odin") do has_file_a = true
			if strings.has_suffix(fp, "file_b.odin") do has_file_b = true
		}
		testing.expectf(t, r_ok && rplan.files_touched == 1 && rplan.total_edits == 2 && has_file_a && !has_file_b,
			"@(private=\"file\") rename must touch ONLY file_a.odin (got files=%d edits=%d a=%v b=%v)", rplan.files_touched, rplan.total_edits, has_file_a, has_file_b)
	}

	// 3. Domain 3: `tlv_reset_live_field_to_zero` cleanly releases & zeroes dynamic/string field
	{
		s_val := strings.clone("overridden_name")
		testing.expect(t, engine.tlv_reset_live_field_to_zero(&s_val, typeid_of(string)), "tlv_reset_live_field_to_zero must succeed")
		testing.expect_value(t, s_val, "")
	}

	// 4. Domain 4: `fe.add_bookmark` rejects out-of-root external paths
	{
		testing.expect(t, !fe.add_bookmark("Escape", "C:/Windows/System32"), "add_bookmark must reject paths outside Project/Engine roots")
	}
}

// 28. Iteration 27 regression coverage:
//   - Domain 1: `sdf_convex_proxy_from_planes` off-origin `{500,0,500}` box + degenerate `<4` planes nil return
//   - Domain 2: VM `vg_vm_verify_program` passes `.Call_Hot_Proc` high/low byte encoding, embedded `using`
//     `bit_field` bit_offset shift past leading `f32`, `slot_write_string_ref` 600B safe write without OOB,
//     `[4]int` -> `.Int64` pin parsing, and non-aliasing of local param named `"self"`
//   - Domain 3: Cross-file `odin_intel` struct layout (`^Small`, `Maybe(^Small)`, `#simd[4]f32`, `#soa[]Small`,
//     `#soa^Small`), Prefab added component survival across Save #1 -> Reload #1 -> Save #2 -> Reload #2
//     (on BOTH child & host without duplication), depth-2 nested prefab structural edits (`Added_Component`,
//     `Removed_Component`, `Added_Object`, `Removed_Object`), repeated nested prefab Apply target disambiguation,
//     and Variant depth-2 override preservation (`V -> A -> B -> C`)
//   - Domain 4: `input_actions_reload_for_active_project` fallback without mounted VFS `.pak`
@(test)
test_v01_iter27_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Domain 1: `sdf_convex_proxy_from_planes` far from origin (`{500,0,500}`) + degenerate planes
	{
		cx, cy, cz := f32(500.0), f32(0.0), f32(500.0)
		box_planes := [6][4]f32{
			{ 1,  0,  0,  cx + 1.0},
			{-1,  0,  0, -cx + 1.0},
			{ 0,  1,  0,  cy + 1.0},
			{ 0, -1,  0, -cy + 1.0},
			{ 0,  0,  1,  cz + 1.0},
			{ 0,  0, -1, -cz + 1.0},
		}
		cp := sdf.sdf_convex_proxy_from_planes(box_planes[:])
		testing.expect(t, cp != nil, "off-origin box at {500,0,500} must produce a valid convex proxy")
		if cp != nil {
			defer sdf.sdf_convex_proxy_destroy(cp)
			testing.expectf(t, len(cp.verts) == 8 && len(cp.tris) == 12,
				"box convex proxy must have 8 verts and 12 tris (got v=%d t=%d)", len(cp.verts), len(cp.tris))
			vmin := cp.verts[0]
			vmax := cp.verts[0]
			for v in cp.verts {
				vmin = {min(vmin.x, v.x), min(vmin.y, v.y), min(vmin.z, v.z)}
				vmax = {max(vmax.x, v.x), max(vmax.y, v.y), max(vmax.z, v.z)}
			}
			testing.expectf(t, abs(vmin.x - 499.0) < 1e-2 && abs(vmax.x - 501.0) < 1e-2 &&
				abs(vmin.z - 499.0) < 1e-2 && abs(vmax.z - 501.0) < 1e-2,
				"box bounds must match {499..501, -1..1, 499..501} (got min=%v max=%v)", vmin, vmax)
		}
		degen := [3][4]f32{{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}}
		cp_nil := sdf.sdf_convex_proxy_from_planes(degen[:])
		testing.expect(t, cp_nil == nil, "degenerate <4 planes must return nil")
	}

	// 2. Domain 2: VM `.Call_Hot_Proc` verify + embedded `using` bit_field offset + `slot_write_string_ref` + `[4]int` + `"self"` param
	{
		// 2a. `slot_write_string_ref` on By_Reference `^string` with 600B string and `api == nil` must derive
		//     length from the 1-byte `""` intern fallback (`len == 0`) instead of OOB-slicing 600 bytes!
		target_str := "initial"
		s_slot := hot.Hot_Slot{
			pin_type  = .String,
			pass_mode = .By_Reference,
			ref_ptr   = &target_str,
			byte_size = u32(size_of(string)),
		}
		long_str := strings.repeat("A", 600, context.temp_allocator)
		hot.slot_write_string_ref(nil, &s_slot, long_str)
		testing.expect_value(t, len(target_str), 0)

		// 2b. Embedded `using` bit_field after leading f32 shifts bit_offset >= 32 & preserves leading f32!
		src_ubf := `package game
Flags8 :: bit_field u8 {
	a: u8 | 3,
	b: u8 | 5,
}
Packet :: struct {
	score: f32,
	using flags: Flags8,
}
`
		g_ubf: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_ubf)
		_, ok_ubf := engine.vg_lift_odin_source_to_graph(&g_ubf, src_ubf, "iter27_ubf")
		testing.expect(t, ok_ubf, "embedded using bit_field source must lift cleanly")
		fl, sz, _ := engine.vg_struct_layout(&g_ubf, "Packet", context.temp_allocator)
		testing.expectf(t, len(fl) == 3 && fl[0].offset == 0 && fl[1].bit_width == 3 && fl[1].bit_offset == 32 && fl[2].bit_width == 5 && fl[2].bit_offset == 35 && sz == 8,
			"embedded using bit_field must shift bit_offset past leading f32 (got len=%d sz=%d bo1=%d bo2=%d)",
			len(fl), sz, len(fl) > 1 ? fl[1].bit_offset : -1, len(fl) > 2 ? fl[2].bit_offset : -1)

		// Exercise Make_Struct -> Break_Struct so leading `score` is preserved intact!
		mk_u := engine.vg_add_node(&g_ubf, .Make_Struct,  {0, 0},   "Packet")
		bk_u := engine.vg_add_node(&g_ubf, .Break_Struct, {200, 0}, "Packet")
		mk := engine.vg_find_node(&g_ubf, mk_u)
		bk := engine.vg_find_node(&g_ubf, bk_u)
		if mk != nil && bk != nil && len(mk.inputs) >= 3 && len(bk.outputs) >= 3 {
			mk.inputs[0].default_f32 = 42.25
			mk.inputs[1].default_int = 5
			mk.inputs[2].default_int = 19
			append(&g_ubf.variables,
				engine.VG_Var_Decl{name = strings.clone("r_score"), pin_type = .Float},
				engine.VG_Var_Decl{name = strings.clone("r_a"),     pin_type = .U8},
				engine.VG_Var_Decl{name = strings.clone("r_b"),     pin_type = .U8},
			)
			ev_u := engine.vg_add_node(&g_ubf, .Event_Init,   {0, -100})
			s0_u := engine.vg_add_node(&g_ubf, .Set_Variable, {100, -100}, "r_score")
			s1_u := engine.vg_add_node(&g_ubf, .Set_Variable, {200, -100}, "r_a")
			s2_u := engine.vg_add_node(&g_ubf, .Set_Variable, {300, -100}, "r_b")
			append(&g_ubf.wires,
				engine.VG_Wire{from_uid = mk_u, from_pin = 0, to_uid = bk_u, to_pin = 0},
				engine.VG_Wire{from_uid = ev_u, from_pin = 0, to_uid = s0_u, to_pin = 0},
				engine.VG_Wire{from_uid = s0_u, from_pin = 0, to_uid = s1_u, to_pin = 0},
				engine.VG_Wire{from_uid = s1_u, from_pin = 0, to_uid = s2_u, to_pin = 0},
				engine.VG_Wire{from_uid = bk_u, from_pin = 0, to_uid = s0_u, to_pin = 1},
				engine.VG_Wire{from_uid = bk_u, from_pin = 1, to_uid = s1_u, to_pin = 1},
				engine.VG_Wire{from_uid = bk_u, from_pin = 2, to_uid = s2_u, to_pin = 1},
			)
			bb: engine.VG_Runtime_Blackboard
			defer engine.vg_destroy_blackboard(&bb)
			engine.vg_eval_event_live(&g_ubf, &bb, {}, 0.016, .Event_Init)
			testing.expectf(t, abs(bb.slots[0].val_f32 - 42.25) < 1e-4 && bb.slots[1].val_u8 == 5 && bb.slots[2].val_u8 == 19,
				"Packet Make/Break must preserve score=42.25 a=5 b=19 (got %f, %d, %d)",
				bb.slots[0].val_f32, bb.slots[1].val_u8, bb.slots[2].val_u8)
		}

		// 2c. VM verifier MUST accept `.Call_Hot_Proc` (packed `alloc_out << 8 | arg_cnt`)!
		g_hot: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_hot)
		g_hot.name = strings.clone("iter27_hot_vm")
		g_hot.next_uid = 1
		ev_h := engine.vg_add_node(&g_hot, .Event_Init, {})
		call_h := engine.vg_add_node(&g_hot, .Call_Hot_Proc, {100, 0}, "hot.log_info")
		append(&g_hot.wires, engine.VG_Wire{from_uid = ev_h, from_pin = 0, to_uid = call_h, to_pin = 0})
		prog, _ := engine.vg_vm_ensure_compiled(&g_hot)
		testing.expect(t, prog != nil && prog.verified && engine.vg_vm_verify_program(prog),
			"vg_vm_verify_program must accept compiled .Call_Hot_Proc bytecode with packed high-byte max_out")

		// 2d. `[4]int` custom proc param maps to `.Int64` (not 32-bit `.Int`)
		_, pt_arr, ck_arr, ct_arr, _, ok_arr := engine.vg_parse_param_decl("ids: [4]int", &g_hot, context.temp_allocator)
		testing.expectf(t, ok_arr && pt_arr == .Int64 && ck_arr == .Fixed_Array && ct_arr == "[4]int",
			"`ids: [4]int` must parse to Int64 Fixed_Array [4]int (got ok=%v pt=%v ck=%v ct=%s)", ok_arr, pt_arr, ck_arr, ct_arr)

		// 2e. Inline Odin_Node `self.res = 99` must NOT alias `self` to graph `State` (`st.res`) in VM!
		g_self: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_self)
		g_self.name = strings.clone("iter27_self")
		g_self.next_uid = 1
		append(&g_self.variables, engine.VG_Var_Decl{name = strings.clone("res"), pin_type = .Int, default_int = 7})
		ev_s := engine.vg_add_node(&g_self, .Event_Init, {})
		od_s := engine.vg_add_node(&g_self, .Odin_Function_Node, {100, 0}, "self.res = 99")
		if on := engine.vg_find_node(&g_self, od_s); on != nil {
			if on.odin_body != "" do delete(on.odin_body)
			on.odin_body = strings.clone("self.res = 99")
		}
		append(&g_self.wires, engine.VG_Wire{from_uid = ev_s, from_pin = 0, to_uid = od_s, to_pin = 0})
		bb_self: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb_self)
		engine.vg_eval_event_live(&g_self, &bb_self, {}, 0.016, .Event_Init)
		testing.expectf(t, len(bb_self.slots) >= 1 && bb_self.slots[0].val_int == 7,
			"inline Odin_Node `self.res = 99` must NOT alias `self` to `st.res` (expected 7, got %d)",
			len(bb_self.slots) >= 1 ? bb_self.slots[0].val_int : -1)
	}

	// 3. Domain 3a: Cross-file `odin_intel` struct layout (`^Small`, `Maybe(^Small)`, `#simd[4]f32`, `#soa[]Small`, `#soa^Small`)
	{
		dir_il :: "haati/tests/fixtures/_iter27_intel_tmp"
		_ = os.make_directory(dir_il)
		defer _remove_tree(dir_il)
		defs_p, _ := filepath.join({dir_il, "defs.odin"}, context.temp_allocator)
		use_p, _  := filepath.join({dir_il, "use.odin"}, context.temp_allocator)
		defs_src := `package il27
Small     :: struct { a: u8 }
Small_Ptr :: ^Small
Soa_Ptr   :: #soa^Small
Simd4     :: #simd[4]f32
Soa_Slice :: #soa[]Small
`
		use_src := `package il27
Holder :: struct {
	p:    Small_Ptr,
	mp:   Maybe(Small_Ptr),
	sp:   Soa_Ptr,
	msp:  Maybe(Soa_Ptr),
	v:    Simd4,
}
Bad_Soa :: struct {
	s: Soa_Slice,
}
`
		_ = os.write_entire_file(defs_p, transmute([]u8)defs_src)
		_ = os.write_entire_file(use_p, transmute([]u8)use_src)
		idx: intel.Package_Index
		intel.index_init(&idx)
		defer intel.index_destroy(&idx)
		if pkg_il := intel.index_acquire_package(&idx, dir_il); pkg_il != nil {
			intel.index_release_package(pkg_il)
		}
		reps := intel.compute_struct_layouts_from_source(use_src, &idx, context.temp_allocator, use_p)
		found_holder := false
		bad_soa_unknown := false
		for r in reps {
			if r.name == "Holder" {
				found_holder = true
				// p(8,al8) + mp(8,al8) + sp(16,al8) + msp(24,al8) = 56 -> pad 8 -> v(16,al16) = 80B, al=16
				testing.expectf(t, r.total_size == 80 && r.alignment == 16 && len(r.fields) == 5 &&
					r.fields[0].size == 8 && r.fields[1].size == 8 && r.fields[2].size == 16 && r.fields[3].size == 24 && r.fields[4].size == 16 && r.fields[4].align == 16,
					"Holder cross-file layout must be 80B/al16 with field sizes [8,8,16,24,16] (got sz=%d al=%d)", r.total_size, r.alignment)
			}
			if r.name == "Bad_Soa" && r.has_unknown_fields && len(r.fields) == 1 && r.fields[0].unknown_size {
				bad_soa_unknown = true
			}
		}
		testing.expect(t, found_holder, "Holder struct layout must resolve across files")
		testing.expect(t, bad_soa_unknown, "Bad_Soa with `#soa[]Small` must flag has_unknown_fields + unknown_size")
	}

	// 4. Domain 3b: Prefab Added_Component Save#2 survival + Depth-2 structural edits + Repeated nested Apply + Variant depth-2 override
	{
		dir_p :: "haati/tests/fixtures/_iter27_prefab_tmp"
		_ = os.make_directory(dir_p)
		defer {
			_remove_tree(dir_p)
			engine.scene_lib_shutdown()
			engine.asset_db_shutdown()
		}
		engine.asset_db_init(dir_p)
		tc := test_ctx_begin("")
		context.user_ptr = &tc.uc
		defer test_ctx_end(tc)

		// Author Leaf Prefab C (with a child "Core" carrying a Light intensity=1.0)
		p_c := dir_p + "/prefab_c.scene"
		{
			c_root := engine.Transform_Handle(tc.scene.root.handle)
			core_t := engine.transform_new("Core", c_root)
			_, lt := engine.transform_get_or_add_comp(core_t, engine.Light)
			if lt != nil do lt.intensity = 1.0
			testing.expect(t, engine.scene_save(tc.scene, p_c), "save prefab_c")
		}
		g_c_raw, ok_gc := engine.asset_db_get_guid(p_c)
		testing.expect(t, ok_gc, "guid prefab_c")
		g_c := engine.Asset_GUID(g_c_raw)

		// Author Mid Prefab B nesting C (with a child "Extra" we will later remove deeply)
		p_b := dir_p + "/prefab_b.scene"
		{
			sc_b := engine.scene_new()
			engine.sm_scene_set_active(sc_b)
			engine.scene_ensure_root(sc_b)
			tc.scene = sc_b
			b_root := engine.Transform_Handle(sc_b.root.handle)
			_ = engine.scene_instantiate_guid_nested(g_c, b_root)
			extra_t := engine.transform_new("Extra", b_root)
			_, elt := engine.transform_get_or_add_comp(extra_t, engine.Light)
			if elt != nil do elt.intensity = 2.0
			testing.expect(t, engine.scene_save(sc_b, p_b), "save prefab_b")
		}
		g_b_raw, ok_gb := engine.asset_db_get_guid(p_b)
		testing.expect(t, ok_gb, "guid prefab_b")
		g_b := engine.Asset_GUID(g_b_raw)

		// Author Outer Prefab A containing TWO instances of B ("B1" and "B2")
		p_a := dir_p + "/prefab_a.scene"
		{
			sc_a := engine.scene_new()
			engine.sm_scene_set_active(sc_a)
			engine.scene_ensure_root(sc_a)
			tc.scene = sc_a
			a_root := engine.Transform_Handle(sc_a.root.handle)
			b1 := engine.scene_instantiate_guid_nested(g_b, a_root)
			b2 := engine.scene_instantiate_guid_nested(g_b, a_root)
			if t1 := engine.pool_get(&tc.world.transforms, engine.Handle(b1)); t1 != nil { delete(t1.name); t1.name = strings.clone("B1") }
			if t2 := engine.pool_get(&tc.world.transforms, engine.Handle(b2)); t2 != nil { delete(t2.name); t2.name = strings.clone("B2") }
			testing.expect(t, engine.scene_save(sc_a, p_a), "save prefab_a")
		}
		g_a_raw, ok_ga := engine.asset_db_get_guid(p_a)
		testing.expect(t, ok_ga, "guid prefab_a")
		g_a := engine.Asset_GUID(g_a_raw)

		// 4a. Depth-1 Added_Component survival across Save #1 -> Reload #1 -> Save #2 -> Reload #2
		//     (both on prefab child "Core" AND on prefab host root, zero duplication!)
		p_host1 := dir_p + "/host_d1.scene"
		{
			sc_h := engine.scene_new()
			engine.sm_scene_set_active(sc_h)
			engine.scene_ensure_root(sc_h)
			tc.scene = sc_h
			h_root := engine.Transform_Handle(sc_h.root.handle)
			inst_c := engine.scene_instantiate_guid_nested(g_c, h_root)
			core_h := find_nested_named_under_host(&tc.world, sc_h, inst_c, "Core")
			testing.expect(t, core_h != {}, "Core must resolve in inst_c")
			// Add Camera to child Core AND Camera to host inst_c
			_, cam_child := engine.transform_add_comp(core_h, .Camera)
			_, cam_host  := engine.transform_add_comp(inst_c, .Camera)
			testing.expect(t, cam_child != nil && cam_host != nil, "Camera additions must succeed")
			testing.expect(t, engine.scene_save(sc_h, p_host1), "Save #1 host_d1")

			// Reload #1 -> verify both added Cameras exist with count == 1 each -> Save #2!
			r1 := engine.scene_load_single_path(p_host1)
			testing.expect(t, r1 != nil, "Reload #1 host_d1")
			if r1 != nil {
				tc.scene = r1
				r1_inst := engine.nested_scene_resolve_host_handle(r1, &r1.nested_scenes[0])
				r1_core := find_nested_named_under_host(&tc.world, r1, r1_inst, "Core")
				_, c1_ch := engine.transform_get_comp(r1_core, engine.Camera)
				_, c1_ht := engine.transform_get_comp(r1_inst, engine.Camera)
				testing.expect(t, c1_ch != nil && c1_ht != nil, "Reload #1 must restore both child and host Added_Components")
				if rt_ht := engine.pool_get(&tc.world.transforms, engine.Handle(r1_inst)); rt_ht != nil {
					cam_cnt := 0
					for oc in rt_ht.components { if oc.handle.type_key == .Camera do cam_cnt += 1 }
					testing.expect_value(t, cam_cnt, 1)
				}
				testing.expect(t, engine.scene_save(r1, p_host1), "Save #2 host_d1")
			}

			// Reload #2 -> added components MUST STILL BE THERE!
			r2 := engine.scene_load_single_path(p_host1)
			testing.expect(t, r2 != nil, "Reload #2 host_d1")
			if r2 != nil {
				tc.scene = r2
				r2_inst := engine.nested_scene_resolve_host_handle(r2, &r2.nested_scenes[0])
				r2_core := find_nested_named_under_host(&tc.world, r2, r2_inst, "Core")
				_, c2_ch := engine.transform_get_comp(r2_core, engine.Camera)
				_, c2_ht := engine.transform_get_comp(r2_inst, engine.Camera)
				testing.expect(t, c2_ch != nil && c2_ht != nil, "Reload #2 must STILL retain both child and host Added_Components")
			}
		}

		// Recursive child lookup under any subtree root (works for nested AND non-owned children at any depth).
		_find_desc_named :: proc(w: ^engine.World, root: engine.Transform_Handle, name: string) -> engine.Transform_Handle {
			t := engine.pool_get(&w.transforms, engine.Handle(root))
			if t == nil do return {}
			for ch in t.children {
				ct := engine.pool_get(&w.transforms, ch.handle)
				if ct == nil do continue
				ch_h := engine.Transform_Handle(ch.handle)
				if ct.name == name do return ch_h
				if sub := _find_desc_named(w, ch_h, name); sub != {} do return sub
			}
			return {}
		}

		// 4b. Depth-2 structural edits (`Scene -> A -> B`) + Repeated nested prefab Apply (`B2`)
		p_host2 := dir_p + "/host_d2.scene"
		{
			sc_2 := engine.scene_new()
			engine.sm_scene_set_active(sc_2)
			engine.scene_ensure_root(sc_2)
			tc.scene = sc_2
			h2_root := engine.Transform_Handle(sc_2.root.handle)
			inst_a := engine.scene_instantiate_guid_nested(g_a, h2_root)
			b1_h := _find_desc_named(&tc.world, inst_a, "B1")
			b2_h := _find_desc_named(&tc.world, inst_a, "B2")
			testing.expect(t, b1_h != {} && b2_h != {}, "B1 and B2 must resolve under inst_a")

			// Under B1: deep Added_Object + deep Added_Component + deep Removed_Object ("Extra")
			b1_extra := _find_desc_named(&tc.world, b1_h, "Extra")
			b2_extra := _find_desc_named(&tc.world, b2_h, "Extra")
			testing.expect(t, b1_extra != {} && b2_extra != {}, "Extra must exist in both B1 and B2")

			// Add child GameObject "DeepChild" under B1
			_ = engine.transform_new("DeepChild", b1_h)
			// Add Camera component onto B2's Extra
			_, _ = engine.transform_add_comp(b2_extra, .Camera)
			// Remove Light component from B2's Extra
			if l_ow, _ := engine.transform_get_comp(b2_extra, engine.Light); l_ow.handle != {} {
				engine.transform_remove_comp(b2_extra, l_ow.handle)
			}
			// Record deep Removed_Object for B1's Extra and destroy it
			if et1 := engine.pool_get(&tc.world.transforms, engine.Handle(b1_extra)); et1 != nil {
				_, ok_ro := engine.nested_scene_record_object_removed(sc_2, b1_h, et1.local_id)
				testing.expect(t, ok_ro, "deep Removed_Object record on B1/Extra must succeed")
				engine.transform_destroy(b1_extra)
			}
			// Also override B2's Core Light intensity -> test repeated-prefab Apply target resolution on B2!
			b2_core := _find_desc_named(&tc.world, b2_h, "Core")
			if _, lt2 := engine.transform_get_comp(b2_core, engine.Light); lt2 != nil {
				lt2.intensity = 7.75
			}

			testing.expect(t, engine.scene_save(sc_2, p_host2), "Save #1 host_d2")

			// Reload #1 -> verify ALL 4 deep structural edits AND deep override applied cleanly!
			rd1 := engine.scene_load_single_path(p_host2)
			testing.expect(t, rd1 != nil, "Reload #1 host_d2")
			if rd1 != nil {
				tc.scene = rd1
				ns_a := &rd1.nested_scenes[0]
				ra_h := engine.nested_scene_resolve_host_handle(rd1, ns_a)
				rb1 := _find_desc_named(&tc.world, ra_h, "B1")
				rb2 := _find_desc_named(&tc.world, ra_h, "B2")
				testing.expect(t, _find_desc_named(&tc.world, rb1, "DeepChild") != {},
					"Reload #1 must restore deep Added_Object DeepChild under B1")
				testing.expect(t, _find_desc_named(&tc.world, rb1, "Extra") == {},
					"Reload #1 must suppress deep Removed_Object Extra under B1")
				rb2_ex := _find_desc_named(&tc.world, rb2, "Extra")
				testing.expect(t, rb2_ex != {}, "B2/Extra must still exist")
				_, rb2_cam := engine.transform_get_comp(rb2_ex, engine.Camera)
				_, rb2_lgt := engine.transform_get_comp(rb2_ex, engine.Light)
				testing.expect(t, rb2_cam != nil, "Reload #1 must restore deep Added_Component Camera on B2/Extra")
				testing.expect(t, rb2_lgt == nil, "Reload #1 must suppress deep Removed_Component Light on B2/Extra")

				// Verify repeated-prefab Apply targets for B2's override resolve cleanly!
				found_b2_ov := false
				for ov in ns_a.overrides {
					if ov.property_path == "intensity" {
						found_b2_ov = true
						tgts := engine.nested_scene_apply_targets(rd1, ns_a, ov.target)
						testing.expectf(t, len(tgts) >= 3 && tgts[len(tgts) - 1].guid == g_c && tgts[len(tgts) - 1].is_owner,
							"repeated nested prefab Apply targets on B2/Core must resolve full chain to C (got len=%d)", len(tgts))
					}
				}
				testing.expect(t, found_b2_ov, "expected depth-2 intensity override on B2/Core")

				// Save #2 + Reload #2 -> ALL 4 deep structural edits MUST survive Save #2!
				testing.expect(t, engine.scene_save(rd1, p_host2), "Save #2 host_d2")
			}
			rd2 := engine.scene_load_single_path(p_host2)
			testing.expect(t, rd2 != nil, "Reload #2 host_d2")
			if rd2 != nil {
				tc.scene = rd2
				ra_h := engine.nested_scene_resolve_host_handle(rd2, &rd2.nested_scenes[0])
				rb1 := _find_desc_named(&tc.world, ra_h, "B1")
				rb2 := _find_desc_named(&tc.world, ra_h, "B2")
				testing.expect(t, _find_desc_named(&tc.world, rb1, "DeepChild") != {},
					"Reload #2 must retain deep Added_Object DeepChild")
				testing.expect(t, _find_desc_named(&tc.world, rb1, "Extra") == {},
					"Reload #2 must retain deep Removed_Object suppression")
				rb2_ex := _find_desc_named(&tc.world, rb2, "Extra")
				_, rb2_cam := engine.transform_get_comp(rb2_ex, engine.Camera)
				_, rb2_lgt := engine.transform_get_comp(rb2_ex, engine.Light)
				testing.expect(t, rb2_cam != nil && rb2_lgt == nil,
					"Reload #2 must retain deep Added_Component and Removed_Component on B2/Extra")
			}
		}

		// 4c. Variant depth-2 override (`Variant V -> A -> B -> C`): nesting V in S must preserve V's override on C!
		p_v := dir_p + "/variant_a.scene"
		testing.expect(t, engine.scene_create_variant_file(p_a, p_v), "create variant of A")
		asset_pipeline.asset_db_refresh()
		{
			sc_v := engine.scene_load_single_path(p_v)
			testing.expect(t, sc_v != nil, "load variant_a top-level")
			if sc_v != nil {
				tc.scene = sc_v
				v_root := engine.Transform_Handle(sc_v.root.handle)
				vb1 := _find_desc_named(&tc.world, v_root, "B1")
				vb1_core := _find_desc_named(&tc.world, vb1, "Core")
				_, v_lt := engine.transform_get_comp(vb1_core, engine.Light)
				testing.expect(t, v_lt != nil, "variant_a must resolve B1/Core Light")
				if v_lt != nil {
					v_lt.intensity = 13.5
				}
				testing.expect(t, engine.scene_save(sc_v, p_v), "save variant_a with depth-2 override on C")
			}
		}
		g_v_raw, ok_gv := engine.asset_db_get_guid(p_v)
		testing.expect(t, ok_gv, "guid variant_a")
		g_v := engine.Asset_GUID(g_v_raw)
		{
			sc_sv := engine.scene_new()
			engine.sm_scene_set_active(sc_sv)
			engine.scene_ensure_root(sc_sv)
			tc.scene = sc_sv
			sv_root := engine.Transform_Handle(sc_sv.root.handle)
			inst_v := engine.scene_instantiate_guid_nested(g_v, sv_root)
			sv_b1 := _find_desc_named(&tc.world, inst_v, "B1")
			sv_core := _find_desc_named(&tc.world, sv_b1, "Core")
			_, sv_lt := engine.transform_get_comp(sv_core, engine.Light)
			testing.expectf(t, sv_lt != nil && abs(sv_lt.intensity - 13.5) < 1e-4,
				"nested Variant V (V->A->B->C) must preserve depth-2 override intensity=13.5 (got %v)",
				sv_lt != nil ? sv_lt.intensity : -1.0)
		}
	}

	// 5. Domain 4: `input_actions_reload_for_active_project` fallback loads `input_actions/input_actions.odin` without mounted `.pak`
	{
		orig_cwd, _ := os.get_working_directory(context.temp_allocator)
		dir_ia :: "haati/tests/fixtures/_iter27_ia_tmp"
		sub_ia :: dir_ia + "/input_actions"
		_ = os.make_directory(dir_ia)
		_ = os.make_directory(sub_ia)
		ia_file :: sub_ia + "/input_actions.odin"
		ia_defs := [1]engine.Input_Action_Def{
			{occupied = true, id = 1, name = "Iter27Dash"},
		}
		ia_src := engine.input_actions_serialize_odin(ia_defs[:], context.temp_allocator)
		_ = os.write_entire_file(ia_file, transmute([]u8)ia_src)
		defer {
			_ = os.set_working_directory(orig_cwd)
			engine.input_actions_set_storage_override("")
			engine.input_actions_reload_for_active_project()
			_remove_tree(dir_ia)
		}
		if engine.active_project_root() == "" {
			engine.input_actions_set_storage_override("")
			_ = os.set_working_directory(dir_ia)
			testing.expect(t, !engine.vfs_is_mounted(), "VFS must NOT be mounted in unpacked standalone mode")
			engine.input_actions_reload_for_active_project()
			_, has_dash := engine.input_action_find_by_name("Iter27Dash")
			testing.expect(t, has_dash, "unpacked standalone fallback must load input_actions/input_actions.odin when VFS is not mounted")
		}
	}
}

@(test)
test_v01_iter28_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Domain 1: Warped Compound `.Sphere`/`.Capsule`/`.Cylinder` contacts, XPBD wake-substep broadphase
	//    refresh, and `sdf_capsule_cast` / `sdf_probe_surface(.Box)` against bend-warped SDF bodies.
	{
		cfg := sdf.sdf_default_config()
		cfg.use_linearized_solver = false
		cfg.substeps = 4
		sw := sdf.sdf_world_create(cfg)
		defer sdf.sdf_world_destroy(sw)

		plane_id := sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
		warp_list := sdf.SDF_Bend_Warp_List{
			count = 1,
		}
		warp_list.warps[0] = sdf.SDF_Bend_Warp{
			pivot     = {0, 0, 0},
			beam_axis = {1, 0, 0},
			bend_dir  = {0, 1, 0},
			hinge_rot = {0, 0, 1},
			half_span = 1.0,
			max_angle = 0.25,
		}

		// 1a. Warped compounds with Sphere, Capsule, and Cylinder sub-shapes colliding against ground plane
		sub_sph := [1]sdf.SDF_Sub_Shape{{
			local_rot = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
			density   = 1.0,
			shape     = sdf.SDF_Shape{kind = .Sphere, radius = 0.5, local_aabb_min = {-0.5, -0.5, -0.5}, local_aabb_max = {0.5, 0.5, 0.5}},
		}}
		sub_cap := [1]sdf.SDF_Sub_Shape{{
			local_rot = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
			density   = 1.0,
			shape     = sdf.SDF_Shape{kind = .Capsule, radius = 0.3, half_height = 0.4, local_aabb_min = {-0.3, -0.7, -0.3}, local_aabb_max = {0.3, 0.7, 0.3}},
		}}
		sub_cyl := [1]sdf.SDF_Sub_Shape{{
			local_rot = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
			density   = 1.0,
			shape     = sdf.SDF_Shape{kind = .Cylinder, radius = 0.4, half_height = 0.5, local_aabb_min = {-0.4, -0.5, -0.4}, local_aabb_max = {0.4, 0.5, 0.4}},
		}}
		cid_sph := sdf.sdf_add_compound(sw, sub_sph[:], {0.0, 0.45, 0.0}, body_type = .Dynamic)
		cid_cap := sdf.sdf_add_compound(sw, sub_cap[:], {3.0, 0.65, 0.0}, body_type = .Dynamic)
		cid_cyl := sdf.sdf_add_compound(sw, sub_cyl[:], {6.0, 0.45, 0.0}, body_type = .Dynamic)
		for bid in ([3]u32{cid_sph, cid_cap, cid_cyl}) {
			sw.bodies[bid].shape.bend_warps = &warp_list
			sw.bodies[bid].shape.local_aabb_min -= {0.4, 0.4, 0.4}
			sw.bodies[bid].shape.local_aabb_max += {0.4, 0.4, 0.4}
			sdf.sdf_update_body_world_aabb(&sw.bodies[bid])
		}
		raw_sc := make([dynamic]sdf.SDF_Contact, 0, 32, context.temp_allocator)
		out_sc := make([dynamic]sdf.SDF_Contact, 0, 16, context.temp_allocator)
		n_sph := sdf.sdf_collide_pair(&sw.bodies[plane_id], &sw.bodies[cid_sph], 0.02, 8, &raw_sc, &out_sc)
		clear(&out_sc)
		n_cap := sdf.sdf_collide_pair(&sw.bodies[plane_id], &sw.bodies[cid_cap], 0.02, 8, &raw_sc, &out_sc)
		clear(&out_sc)
		n_cyl := sdf.sdf_collide_pair(&sw.bodies[plane_id], &sw.bodies[cid_cyl], 0.02, 8, &raw_sc, &out_sc)
		testing.expectf(t, n_sph > 0 && n_cap > 0 && n_cyl > 0,
			"warped compound Sphere/Capsule/Cylinder sub-shapes must all emit narrowphase contacts (sph=%d cap=%d cyl=%d)",
			n_sph, n_cap, n_cyl)
		sdf.sdf_world_step(sw, 1.0 / 60.0)
		testing.expectf(t, sw.bodies[cid_sph].pos.y > 0.49 && sw.bodies[cid_cap].pos.y > 0.69 && sw.bodies[cid_cyl].pos.y > 0.49,
			"warped compounds must be pushed out of the ground plane by XPBD (y=%v/%v/%v)",
			sw.bodies[cid_sph].pos.y, sw.bodies[cid_cap].pos.y, sw.bodies[cid_cyl].pos.y)

		// 1b. Sleeping body resting on ground woken by falling impactor in multi-substep XPBD
		//     must receive floor contacts immediately on remaining substeps (no floor tunneling!).
		sleeper := sdf.sdf_add_box(sw, {15.0, 0.5, 0.0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		sw.bodies[sleeper].sleeping = true
		sw.bodies[sleeper].vel = {0, 0, 0}
		striker := sdf.sdf_add_box(sw, {15.0, 1.48, 0.0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		sw.bodies[striker].vel = {0, -8.0, 0}
		sdf.sdf_world_step(sw, 1.0 / 60.0)
		testing.expectf(t, !sw.bodies[sleeper].sleeping && sw.bodies[sleeper].pos.y > 0.35,
			"woken sleeping body must wake and receive floor contacts on remaining XPBD substeps (sleeping=%v y=%v)",
			sw.bodies[sleeper].sleeping, sw.bodies[sleeper].pos.y)

		// 1c. `sdf_capsule_cast` and `sdf_probe_surface(.Box)` against a strongly bend-warped static beam
		wb := sdf.sdf_add_box(sw, {30.0, 2.0, 0.0}, {2.0, 0.25, 0.25}, body_type = .Static)
		sw.bodies[wb].shape.bend_warps = &warp_list
		sw.bodies[wb].shape.local_aabb_min = {-2.5, -1.5, -0.6}
		sw.bodies[wb].shape.local_aabb_max = {2.5, 1.5, 0.6}
		sdf.sdf_update_body_world_aabb(&sw.bodies[wb])
		cap_hit, ok_cap := sdf.sdf_capsule_cast(sw, {30.0, 4.0, 0.0}, {30.0, 4.4, 0.0}, 0.2, {0, -1, 0}, 5.0)
		testing.expect(t, ok_cap && cap_hit.body_id == wb, "sdf_capsule_cast must hit warped SDF body")
		box_sh := sdf.SDF_Move_Shape{kind = .Box, half_extents = {0.2, 0.2, 0.2}, radius = 0.05}
		box_hit := sdf.sdf_probe_surface(sw, {30.0, 4.0, 0.0}, box_sh, {0, -1, 0}, 5.0)
		testing.expect(t, box_hit.hit && box_hit.body_id == wb, "sdf_probe_surface(.Box) must hit warped SDF body")
	}

	// 2. Domain 2: Anonymous array type_tag hashing, catalog struct layout (`int`/`b32`/`[3]f64`/`[dynamic]`),
	//    truncated `.bodin` V3 zero-leak cleanup, `.BitSet_U8` output slot & `u128` backing transpilation.
	{
		// 2a. Anonymous fixed-array field type tags must distinguish `[5]f32` from `[5]i32`
		Arr_F32 :: struct { vals: [5]f32 }
		Arr_I32 :: struct { vals: [5]i32 }
		f_f32: [2]hot.Hot_State_Field_Desc
		f_i32: [2]hot.Hot_State_Field_Desc
		nb_f32: [2][64]byte
		nb_i32: [2][64]byte
		s_f32, _ := hot.build_state_schema(Arr_F32, f_f32[:], nb_f32[:])
		s_i32, _ := hot.build_state_schema(Arr_I32, f_i32[:], nb_i32[:])
		testing.expectf(t, s_f32.field_count == 1 && s_i32.field_count == 1 && f_f32[0].type_tag != f_i32[0].type_tag,
			"anonymous [5]f32 and [5]i32 fields must hash to distinct type_tags (%x vs %x)",
			f_f32[0].type_tag, f_i32[0].type_tag)

		// 2b. `vg_struct_layout` for `int`, `b32`, `[3]f64`, and `[dynamic]i32` (40 B)
		g_ly: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_ly)
		sd28 := engine.VG_Struct_Decl{
			name   = strings.clone("Layout28"),
			fields = make([dynamic]engine.VG_Struct_Field),
		}
		append(&sd28.fields, engine.VG_Struct_Field{name = strings.clone("n"), pin_type = .Int64, custom_type = strings.clone("int")})
		append(&sd28.fields, engine.VG_Struct_Field{name = strings.clone("flag"), pin_type = .Bool, custom_type = strings.clone("b32")})
		append(&sd28.fields, engine.VG_Struct_Field{name = strings.clone("pos"), pin_type = .Vec3, custom_type = strings.clone("[3]f64")})
		append(&sd28.fields, engine.VG_Struct_Field{name = strings.clone("items"), pin_type = .Int, container_kind = .Dynamic_Array})
		append(&g_ly.structs, sd28)
		fl28, tot28, al28 := engine.vg_struct_layout(&g_ly, "Layout28", context.temp_allocator)
		testing.expectf(t, len(fl28) == 4 && fl28[0].offset == 0 && fl28[1].offset == 8 && fl28[2].offset == 16 && fl28[3].offset == 40 && tot28 == 80 && al28 == 8,
			"vg_struct_layout for int/b32/[3]f64/[dynamic]i32 must match x86_64 ABI (tot=%d al=%d)",
			tot28, al28)

		// 2c. Truncated `.bodin` V3 pin stream must fail cleanly without leaking decoded pin strings
		g_src: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_src)
		_, ok_l28 := engine.vg_lift_odin_source_to_graph(&g_src, `package trunc28
BP_State :: struct { x: f32 }
@(event = "init")
on_init :: proc(st: ^BP_State) { st.x = 1.0 }
`, "trunc28", context.temp_allocator)
		testing.expect(t, ok_l28, "trunc28 lift must succeed")
		full_b3 := engine.vg_serialize_bodin_v3(&g_src, {}, 1.0, 0, context.temp_allocator)
		for cut := len(full_b3) - 1; cut >= max(len(full_b3) - 64, 16); cut -= 7 {
			g_bad: engine.Visual_Graph
			_, _, _, ok_bad := engine.vg_parse_bodin_v3(&g_bad, full_b3[:cut])
			engine.vg_destroy_graph(&g_bad)
			testing.expect(t, !ok_bad, "truncated .bodin V3 payload must reject cleanly with 0 leaks")
		}

		// 2d. `.BitSet_U8` output slot with enum + 70-member bit_set (`u128` backing) transpilation
		g_bs: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_bs)
		append(&g_bs.enums, engine.VG_Enum_Decl{
			name = strings.clone("MiniFlag"),
			variants = make([dynamic]string),
		})
		append(&g_bs.enums[0].variants, strings.clone("A"), strings.clone("B"))
		big_ed := engine.VG_Enum_Decl{
			name = strings.clone("BigFlag"),
			variants = make([dynamic]string),
		}
		for bi in 0 ..< 70 {
			append(&big_ed.variants, strings.clone(strings.concatenate({"F", bi < 10 ? "0" : "", bi < 10 ? string([]u8{u8('0' + bi)}) : "99"}, context.temp_allocator)))
		}
		append(&g_bs.enums, big_ed)
		n_bs := engine.VG_Node{
			uid             = 1,
			kind            = .Call_Proc,
			hot_proc_target = strings.clone("get_flags"),
			title           = strings.clone("get_flags"),
			enabled         = true,
			inputs          = make([dynamic]engine.VG_Pin_Def),
			outputs         = make([dynamic]engine.VG_Pin_Def),
		}
		append(&n_bs.outputs, engine.VG_Pin_Def{
			name             = strings.clone("out_mini"),
			pin_type         = .BitSet_U8,
			custom_type_name = strings.clone("MiniFlag"),
		})
		append(&n_bs.outputs, engine.VG_Pin_Def{
			name             = strings.clone("out_big"),
			pin_type         = .BitSet_U8,
			custom_type_name = strings.clone("bit_set[BigFlag; u128]"),
		})
		append(&g_bs.nodes, n_bs)
		em_bs, _ := vs.transpile_graph_to_odin(&g_bs, context.temp_allocator)
		testing.expect(t, !strings.contains(em_bs, "transmute(MiniFlag)"),
			"BitSet_U8 output slot must transmute to `bit_set[MiniFlag]`, never raw enum `MiniFlag`")
	}

	// 3. Domain 3: Prefab Variant non-root child addition, nested `Added_Object` subtree Save #1 -> Save #2
	//    idempotency, scene override targeting outer-prefab-added component, `odin_intel` ABI & `using import`
	//    package-scope shadow, and one-shot `GPU_VFX_Emitter` stopping after duration.
	{
		// 3a. `odin_intel` ABI edge cases
		src_abi := `package iter28_abi
import "core:c"
proc_info :: struct {
	a: u64,
	b: u64,
	c: u64,
}
Empty_Union :: union {}
Packed_Align :: struct #packed #align(16) {
	tag: u8,
	val: u32,
}
Holder_28 :: struct {
	ci:   c.int,
	pi:   proc_info,
	fcd:  [dynamic; 4]u8,
	pa:   Packed_Align,
	eu:   Empty_Union,
	mtid: Maybe(typeid),
}
`
		reps28 := intel.compute_struct_layouts_from_source(src_abi, nil, context.temp_allocator, "iter28_abi.odin")
		found_h28 := false
		for rep in reps28 {
			if rep.name == "Holder_28" {
				found_h28 = true
				testing.expectf(t, !rep.has_unknown_fields && len(rep.fields) == 6,
					"Holder_28 must resolve all 6 fields with 0 unknowns (unk=%v n=%d)", rep.has_unknown_fields, len(rep.fields))
				if len(rep.fields) == 6 {
					testing.expectf(t, rep.fields[0].size == 4 && rep.fields[0].align == 4, "c.int must be 4B/al4 (got %d/%d)", rep.fields[0].size, rep.fields[0].align)
					testing.expectf(t, rep.fields[1].size == 24 && rep.fields[1].align == 8, "proc_info struct must be 24B/al8, not 8B proc ptr (got %d/%d)", rep.fields[1].size, rep.fields[1].align)
					testing.expectf(t, rep.fields[2].size == 16 && rep.fields[2].align == 8, "[dynamic; 4]u8 must be 16B/al8 (got %d/%d)", rep.fields[2].size, rep.fields[2].align)
					testing.expectf(t, rep.fields[3].size == 16 && rep.fields[3].align == 16, "struct #packed #align(16) must be 16B/al16 (got %d/%d)", rep.fields[3].size, rep.fields[3].align)
					testing.expectf(t, rep.fields[4].size == 0 && rep.fields[4].align == 1, "union {} must be 0B/al1 (got %d/%d)", rep.fields[4].size, rep.fields[4].align)
					testing.expectf(t, rep.fields[5].size == 8 && rep.fields[5].align == 8, "Maybe(typeid) must be 8B/al8 (got %d/%d)", rep.fields[5].size, rep.fields[5].align)
				}
			}
		}
		testing.expect(t, found_h28, "Holder_28 layout report must be produced")

		// 3b. Cross-package `using import` shadowed by package-scope declaration must NOT be renamed
		dir_rn  :: "haati/tests/fixtures/_iter28_rn_tmp"
		dir_lib :: dir_rn + "/lib"
		dir_app :: dir_rn + "/app"
		_ = os.make_directory(dir_rn)
		_ = os.make_directory(dir_lib)
		_ = os.make_directory(dir_app)
		defer _remove_tree(dir_rn)
		lib_path :: dir_lib + "/lib.odin"
		app_path :: dir_app + "/app.odin"
		lib_src := "package lib\nTarget_Sym :: proc() {}\n"
		app_src := "package app\nusing import \"../lib\"\nTarget_Sym :: proc() {}\ncall_it :: proc() { Target_Sym() }\n"
		_ = os.write_entire_file(lib_path, transmute([]u8)lib_src)
		_ = os.write_entire_file(app_path, transmute([]u8)app_src)
		idx28: intel.Package_Index
		intel.index_init(&idx28)
		defer intel.index_destroy(&idx28)
		d_lib, d_app: intel.Document
		testing.expect(t, intel.document_init(&d_lib, lib_path, context.allocator), "d_lib init")
		defer intel.document_destroy(&d_lib, context.allocator)
		testing.expect(t, intel.document_init(&d_app, app_path, context.allocator), "d_app init")
		defer intel.document_destroy(&d_app, context.allocator)
		_ = intel.document_update(&d_lib, lib_src, 1)
		_ = intel.document_update(&d_app, app_src, 1)
		open28 := [2]^intel.Document{&d_lib, &d_app}
		wdirs28 := [1]string{dir_rn}
		sym_off := strings.index(lib_src, "Target_Sym")
		refs28 := intel.find_workspace_references(&d_lib, &idx28, nil, sym_off, open28[:], wdirs28[:], context.temp_allocator)
		hit_app := false
		for r in refs28 {
			if strings.contains(r.file_path, "app.odin") do hit_app = true
		}
		testing.expect(t, !hit_app, "package-scope Target_Sym in app.odin must shadow `using import ../lib` and NOT be renamed")

		// 3c. Prefab Variant non-root child addition + Nested Added_Object subtree Save #2 idempotency
		//     + Scene override targeting outer-prefab-added component
		dir_pf :: "haati/tests/fixtures/_iter28_pf_tmp"
		_ = os.make_directory(dir_pf)
		defer {
			_remove_tree(dir_pf)
			engine.asset_db_shutdown()
		}
		engine.asset_db_init(dir_pf)

		find_desc_28 :: proc(w: ^engine.World, root: engine.Transform_Handle, name: string) -> engine.Transform_Handle {
			if root == {} || !engine.pool_valid(&w.transforms, engine.Handle(root)) do return {}
			tr := engine.pool_get(&w.transforms, engine.Handle(root))
			if tr == nil do return {}
			if tr.name == name do return root
			for ch in tr.children {
				if got := find_desc_28(w, engine.Transform_Handle(ch.handle), name); got != {} do return got
			}
			return {}
		}

		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}

		// Inner prefab `p_inner.scene` with child `SubA`
		p_in   :: dir_pf + "/p_inner.scene"
		p_out  :: dir_pf + "/p_outer.scene"
		p_var  :: dir_pf + "/p_var.scene"
		p_host :: dir_pf + "/p_host.scene"
		{
			sc_in := engine.scene_new()
			engine.sm_scene_set_active(sc_in)
			engine.scene_ensure_root(sc_in)
			tc.scene = sc_in
			_ = engine.transform_new("SubA", engine.Transform_Handle(sc_in.root.handle))
			testing.expect(t, engine.scene_save(sc_in, p_in), "save p_inner")
		}
		asset_pipeline.asset_db_refresh()
		g_in_raw, ok_gin := engine.asset_db_get_guid(p_in)
		testing.expect(t, ok_gin, "guid p_inner")
		g_in := engine.Asset_GUID(g_in_raw)

		// Variant `p_var.scene` of `p_inner`: add non-root child `VarChild` under `SubA` -> Save #1 -> Reload -> Save #2
		testing.expect(t, engine.scene_create_variant_file(p_in, p_var), "create variant p_var")
		{
			sc_v := engine.scene_load_single_path(p_var)
			testing.expect(t, sc_v != nil, "load p_var")
			if sc_v != nil {
				tc.scene = sc_v
				suba := find_desc_28(&tc.world, engine.Transform_Handle(sc_v.root.handle), "SubA")
				testing.expect(t, suba != {}, "SubA must exist in p_var")
				_ = engine.transform_new("VarChild", suba)
				testing.expect(t, engine.scene_save(sc_v, p_var), "Save #1 p_var with non-root VarChild")
			}
			sc_v2 := engine.scene_load_single_path(p_var)
			testing.expect(t, sc_v2 != nil, "Reload #1 p_var")
			if sc_v2 != nil {
				tc.scene = sc_v2
				suba2 := find_desc_28(&tc.world, engine.Transform_Handle(sc_v2.root.handle), "SubA")
				vc2 := find_desc_28(&tc.world, suba2, "VarChild")
				testing.expect(t, vc2 != {}, "Reload #1 p_var must graft VarChild under non-root SubA (not drop or flatten!)")
				testing.expect(t, engine.scene_save(sc_v2, p_var), "Save #2 p_var")
			}
		}

		// Outer prefab `p_outer.scene`: nests `p_inner` and adds a `Light` onto `SubA`
		{
			sc_o := engine.scene_new()
			engine.sm_scene_set_active(sc_o)
			engine.scene_ensure_root(sc_o)
			tc.scene = sc_o
			ih := engine.scene_instantiate_guid_nested(g_in, engine.Transform_Handle(sc_o.root.handle))
			suba := find_desc_28(&tc.world, ih, "SubA")
			_, lt := engine.transform_get_or_add_comp(suba, engine.Light)
			if lt != nil do lt.intensity = 2.5
			testing.expect(t, engine.scene_save(sc_o, p_out), "save p_outer")
		}
		asset_pipeline.asset_db_refresh()
		g_out_raw, ok_gout := engine.asset_db_get_guid(p_out)
		testing.expect(t, ok_gout, "guid p_outer")
		g_out := engine.Asset_GUID(g_out_raw)

		// Host scene `p_host.scene`: nests `p_outer`, overrides the outer-added Light to 9.25,
		// AND adds `ParentAdd` -> `SubAdd` subtree under `SubA`, then tests Save #1 -> Reload #1 -> Save #2 -> Reload #2!
		{
			sc_h := engine.scene_new()
			engine.sm_scene_set_active(sc_h)
			engine.scene_ensure_root(sc_h)
			tc.scene = sc_h
			oh := engine.scene_instantiate_guid_nested(g_out, engine.Transform_Handle(sc_h.root.handle))
			suba := find_desc_28(&tc.world, oh, "SubA")
			_, lt := engine.transform_get_comp(suba, engine.Light)
			testing.expect(t, lt != nil, "p_outer-added Light must exist on SubA")
			if lt != nil do lt.intensity = 9.25
			pa := engine.transform_new("ParentAdd", suba)
			_ = engine.transform_new("SubAdd", pa)
			testing.expect(t, engine.scene_save(sc_h, p_host), "Save #1 p_host")
		}
		count_named_in_tree :: proc(w: ^engine.World, root: engine.Transform_Handle, name: string) -> int {
			if root == {} || !engine.pool_valid(&w.transforms, engine.Handle(root)) do return 0
			tr := engine.pool_get(&w.transforms, engine.Handle(root))
			if tr == nil do return 0
			cnt := 1 if tr.name == name else 0
			for ch in tr.children {
				cnt += count_named_in_tree(w, engine.Transform_Handle(ch.handle), name)
			}
			return cnt
		}
		{
			sc_r1 := engine.scene_load_single_path(p_host)
			testing.expect(t, sc_r1 != nil, "Reload #1 p_host")
			if sc_r1 != nil {
				tc.scene = sc_r1
				rh := engine.Transform_Handle(sc_r1.root.handle)
				suba := find_desc_28(&tc.world, rh, "SubA")
				_, lt := engine.transform_get_comp(suba, engine.Light)
				testing.expectf(t, lt != nil && abs(lt.intensity - 9.25) < 1e-4,
					"Reload #1 must retain scene override on outer-prefab-added Light (got %v)", lt != nil ? lt.intensity : -1.0)
				testing.expectf(t, count_named_in_tree(&tc.world, rh, "ParentAdd") == 1 && count_named_in_tree(&tc.world, rh, "SubAdd") == 1,
					"Reload #1 must have exactly 1 ParentAdd and 1 SubAdd")
				testing.expect(t, engine.scene_save(sc_r1, p_host), "Save #2 p_host")
			}
			sc_r2 := engine.scene_load_single_path(p_host)
			testing.expect(t, sc_r2 != nil, "Reload #2 p_host")
			if sc_r2 != nil {
				tc.scene = sc_r2
				rh := engine.Transform_Handle(sc_r2.root.handle)
				suba := find_desc_28(&tc.world, rh, "SubA")
				_, lt := engine.transform_get_comp(suba, engine.Light)
				testing.expectf(t, lt != nil && abs(lt.intensity - 9.25) < 1e-4,
					"Reload #2 must retain scene override on outer-prefab-added Light (got %v)", lt != nil ? lt.intensity : -1.0)
				testing.expectf(t, count_named_in_tree(&tc.world, rh, "ParentAdd") == 1 && count_named_in_tree(&tc.world, rh, "SubAdd") == 1,
					"Save #2 -> Reload #2 must be idempotent with exactly 1 ParentAdd and 1 SubAdd (got %d/%d)",
					count_named_in_tree(&tc.world, rh, "ParentAdd"), count_named_in_tree(&tc.world, rh, "SubAdd"))
			}
		}

		// 3d. One-shot `GPU_VFX_Emitter` (`looping = false`) must stop after `life_max` elapses
		{
			sc_vfx := engine.scene_new()
			engine.sm_scene_set_active(sc_vfx)
			engine.scene_ensure_root(sc_vfx)
			tc.scene = sc_vfx
			vh := engine.transform_new("OneShotVFX", engine.Transform_Handle(sc_vfx.root.handle))
			_, em := engine.transform_get_or_add_comp(vh, engine.GPU_VFX_Emitter)
			testing.expect(t, em != nil, "GPU_VFX_Emitter added")
			if em != nil {
				em.looping = false
				em.life_max = 0.25
				em.playing = true
				em.spawn_rate = 100.0
				em._play_elapsed = 0.0
				engine.gpu_vfx_tick(0.05)
				engine.gpu_vfx_tick(0.05)
				testing.expect(t, em.playing, "one-shot emitter must remain playing before life_max duration")
				for _ in 0 ..< 4 {
					engine.gpu_vfx_tick(0.05)
				}
				testing.expect(t, !em.playing, "one-shot emitter must stop automatically once life_max duration elapses")
			}
			engine.gpu_vfx_clear_all()
		}
	}
}

@(test)
test_v01_iter29_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Domain 1: Mixed SI/XPBD partition must NOT re-inject SI bodies into XPBD on substep wake (no 4x velocity explosion!).
	{
		cfg := sdf.sdf_default_config()
		cfg.use_linearized_solver = true
		cfg.substeps = 4
		sw := sdf.sdf_world_create(cfg)
		defer sdf.sdf_world_destroy(sw)

		_ = sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
		// 10 awake SI convex boxes moving horizontally at gentle 1.0 m/s
		si_ids: [10]u32
		for i in 0 ..< 10 {
			si_ids[i] = sdf.sdf_add_box(sw, {f32(i) * 3.0, 2.0, 0.0}, {0.4, 0.4, 0.4}, body_type = .Dynamic)
			sw.bodies[si_ids[i]].vel = {1.0, 0.0, 0.0}
		}
		// 1 XPBD jointed striker waking 1 sleeping box on substep 0 (forces `did_si_partition = true` + `refresh_bp = true`)
		anc := sdf.sdf_add_box(sw, {-20.0, 3.0, 0.0}, {0.3, 0.3, 0.3}, body_type = .Static)
		striker := sdf.sdf_add_box(sw, {-20.0, 1.48, 0.0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		sw.bodies[striker].vel = {0, -8.0, 0}
		_ = sdf.sdf_add_slider_joint(sw, anc, striker, {-20.0, 2.0, 0.0}, {0, 0, 0}, {0, 1, 0}, {0, 1, 0}, -3.0, 3.0, true)
		sleeper := sdf.sdf_add_box(sw, {-20.0, 0.5, 0.0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		sw.bodies[sleeper].sleeping = true
		sw.bodies[sleeper].vel = {0, 0, 0}

		sdf.sdf_world_step(sw, 1.0 / 60.0)
		testing.expect(t, !sw.bodies[sleeper].sleeping, "sleeper must wake on striker impact")
		for bid in si_ids {
			testing.expectf(t, abs(sw.bodies[bid].vel.x - 1.0) < 0.25 && sw.bodies[bid].pos.y > 1.8,
				"SI body %d must not get 4x velocity explosion or double-integration on XPBD wake (vx=%v y=%v)",
				bid, sw.bodies[bid].vel.x, sw.bodies[bid].pos.y)
		}
	}

	// 2. Domain 2: Reserved nil hot proc, sandboxed hot.async_for, transpiler deep-nesting guard,
	//    recursive RTTI schema hashing, strict `slot_read_struct`, pointer field layout (8B), and Material V2 raw UBO ident.
	{
		// 2a. `hot_proc_exists` must be false for reserved nil slot (`active_fn == nil`)
		slot_nil := engine.hot_proc_slot_index("iter29_reserved_nil_proc_xyz", true)
		testing.expect(t, slot_nil >= 0, "reserving hot proc slot must return valid slot index")
		testing.expect(t, !engine.hot_proc_exists("iter29_reserved_nil_proc_xyz"),
			"hot_proc_exists must return false when reserved slot has active_fn == nil")

		// 2b. `hot_async_for` must isolate faults inside user worker callbacks without crashing host
		bad_worker :: proc "c" (s, e: i32, ud: rawptr) {
			_ = s; _ = e; _ = ud
			context = runtime.default_context()
			assert(false, "iter29 intentional async_for worker fault")
		}
		engine.hot_async_for(8, 4, nil, bad_worker)

		// 2c. Deeply nested parens in `Odin_Function_Node` must not stack-overflow transpiler `parser.parse_file`
		g_deep: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_deep)
		sb_d := strings.builder_make(0, 400, context.temp_allocator)
		for _ in 0 ..< 140 do strings.write_byte(&sb_d, '(')
		strings.write_string(&sb_d, "1")
		for _ in 0 ..< 140 do strings.write_byte(&sb_d, ')')
		append(&g_deep.nodes, engine.VG_Node{
			uid          = 1,
			kind         = .Odin_Function_Node,
			title        = strings.clone("deep_fn"),
			enabled      = true,
			odin_body    = strings.clone(strings.concatenate({"_ = ", strings.to_string(sb_d)}, context.temp_allocator)),
			inputs       = make([dynamic]engine.VG_Pin_Def),
			outputs      = make([dynamic]engine.VG_Pin_Def),
		})
		_, _ = vs.transpile_graph_to_odin(&g_deep, context.temp_allocator)

		// 2d. Structural RTTI schema hashing: `^Foo` vs `^Bar`, `[]f32` vs `[]^Foo`, `[dynamic]i32` vs `[dynamic]^Bar`, nested struct reorder
		Foo29 :: struct { a: i32, b: f32 }
		Bar29 :: struct { b: f32, a: i32 }
		St_PtrA :: struct { p: ^Foo29 }
		St_PtrB :: struct { p: ^Bar29 }
		St_SlA  :: struct { xs: []f32 }
		St_SlB  :: struct { xs: []^Foo29 }
		St_DaA  :: struct { xs: [dynamic]i32 }
		St_DaB  :: struct { xs: [dynamic]^Bar29 }
		St_SubA :: struct { sub: Foo29 }
		St_SubB :: struct { sub: Bar29 }
		f1, f2: [2]hot.Hot_State_Field_Desc
		nb1, nb2: [2][64]byte
		sa, _ := hot.build_state_schema(St_PtrA, f1[:], nb1[:])
		sb, _ := hot.build_state_schema(St_PtrB, f2[:], nb2[:])
		testing.expect(t, f1[0].type_tag != f2[0].type_tag && sa.layout_hash != sb.layout_hash, "^Foo vs ^Bar must have distinct type_tag & layout_hash")
		sa, _ = hot.build_state_schema(St_SlA, f1[:], nb1[:])
		sb, _ = hot.build_state_schema(St_SlB, f2[:], nb2[:])
		testing.expect(t, f1[0].type_tag != f2[0].type_tag && sa.layout_hash != sb.layout_hash, "[]f32 vs []^Foo must have distinct type_tag & layout_hash")
		sa, _ = hot.build_state_schema(St_DaA, f1[:], nb1[:])
		sb, _ = hot.build_state_schema(St_DaB, f2[:], nb2[:])
		testing.expect(t, f1[0].type_tag != f2[0].type_tag && sa.layout_hash != sb.layout_hash, "[dynamic]i32 vs [dynamic]^Bar must have distinct type_tag & layout_hash")
		sa, _ = hot.build_state_schema(St_SubA, f1[:], nb1[:])
		sb, _ = hot.build_state_schema(St_SubB, f2[:], nb2[:])
		testing.expect(t, f1[0].type_tag != f2[0].type_tag && sa.layout_hash != sb.layout_hash, "nested Foo29 vs reordered Bar29 must have distinct type_tag & layout_hash")

		// 2e. `slot_read_struct` must reject non-Struct_Val and zero-byte_size slots (no OOB read)
		v3_val := [3]f32{1, 2, 3}
		bad_slot := hot.Hot_Slot{pin_type = .Vec3, pass_mode = .By_Reference, ref_ptr = &v3_val, byte_size = 0}
		_, ok_bad_st := hot.slot_read_struct(&bad_slot, hot.Move_Shape)
		testing.expect(t, !ok_bad_st, "slot_read_struct must reject non-Struct_Val slot with byte_size == 0")

		// 2f. `vg_scalar_type_size` must return (8, 8) for pointer fields (`^Node`, `^f32`, `^Hot_Raycast_Hit`)
		sz_p1, al_p1 := engine.vg_scalar_type_size(&g_deep, .Struct_Val, "^Node")
		sz_p2, al_p2 := engine.vg_scalar_type_size(&g_deep, .Struct_Val, "^Hot_Raycast_Hit")
		testing.expectf(t, sz_p1 == 8 && al_p1 == 8 && sz_p2 == 8 && al_p2 == 8,
			"pointer struct fields must have size=8, align=8 (got %d/%d and %d/%d)", sz_p1, al_p1, sz_p2, al_p2)

		// 2g. Material Studio V2 preserved `#ifdef` UBO field matching sampler name `tex` must emit `haati_ubo.tex` (never `haati_ubo.tex_2`)
		cat29: mat_studio.GLSL_Node_Catalog
		defer mat_studio.glsl_catalog_destroy(&cat29)
		mat_studio.glsl_catalog_refresh(&cat29, "assets/shaders/lib", context.allocator)
		gm29: mat_studio.Mat_Graph_V2
		defer mat_studio.mat_graph_v2_destroy(&gm29)
		mat_studio.mat_graph_v2_make_default(&gm29, &cat29, "Iter29UboTex", context.allocator)
		gm29.raw_ubo_glsl = strings.clone("#ifdef HAATI_TEST\n    float tex;\n#endif")
		uid_tex := mat_studio.mat_graph_v2_add_uniform_node(&gm29, "tex", .Float, {0.5, 0, 0, 0}, {})
		_ = uid_tex
		em29, ok_m29, _ := mat_studio.mat_v2_emit_glsl(&gm29, &cat29, context.temp_allocator)
		testing.expect(t, ok_m29 && !strings.contains(em29, "haati_ubo.tex_2"),
			"preserved raw_ubo_glsl member `tex` must never be renamed to undeclared `haati_ubo.tex_2`")
	}

	// 3. Domain 3: Root Variant propagation preserves non-root variant-added children & uncomposed lids,
	//    Base -> Variant instance propagation updates live `V` instances in open scenes,
	//    and Odin Intel local rename respects order-independent inner constant shadowing.
	{
		// 3a. Odin Intel local rename must NOT touch `y := x` shadowed by order-independent `x :: 5`
		src_c := "package iter29_const_shadow\nfoo :: proc(x: int) -> int {\n\tif true {\n\t\ty := x\n\t\tx :: 5\n\t\treturn y\n\t}\n\treturn x\n}\n"
		d_c: intel.Document
		testing.expect(t, intel.document_init(&d_c, "iter29_const_shadow.odin", context.allocator), "doc init")
		defer intel.document_destroy(&d_c, context.allocator)
		_ = intel.document_update(&d_c, src_c, 1)
		param_x_off := strings.index(src_c, "(x: int)") + 1
		shadowed_x_off := strings.index(src_c, "y := x") + 5
		refs_c := intel.find_workspace_references(&d_c, nil, nil, param_x_off, nil, nil, context.temp_allocator)
		hit_shadowed := false
		for r in refs_c {
			if r.start_off == shadowed_x_off do hit_shadowed = true
		}
		testing.expect(t, !hit_shadowed, "outer param `x` rename must NOT rewrite `y := x` shadowed by order-independent `x :: 5`")

		// 3b. Open Root Variant propagation (`prefab_propagate(B)`) & Base -> Variant instance propagation
		dir_vp :: "haati/tests/fixtures/_iter29_vp_tmp"
		_ = os.make_directory(dir_vp)
		defer {
			_remove_tree(dir_vp)
			engine.asset_db_shutdown()
		}
		engine.asset_db_init(dir_vp)

		find_desc_29 :: proc(w: ^engine.World, root: engine.Transform_Handle, name: string) -> engine.Transform_Handle {
			if root == {} || !engine.pool_valid(&w.transforms, engine.Handle(root)) do return {}
			tr := engine.pool_get(&w.transforms, engine.Handle(root))
			if tr == nil do return {}
			if tr.name == name do return root
			for ch in tr.children {
				if got := find_desc_29(w, engine.Transform_Handle(ch.handle), name); got != {} do return got
			}
			return {}
		}

		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}

		p_base :: dir_vp + "/base29.scene"
		p_var  :: dir_vp + "/var29.scene"
		{
			sc_b := engine.scene_new()
			engine.sm_scene_set_active(sc_b)
			engine.scene_ensure_root(sc_b)
			tc.scene = sc_b
			suba := engine.transform_new("SubA", engine.Transform_Handle(sc_b.root.handle))
			_, lt := engine.transform_get_or_add_comp(suba, engine.Light)
			if lt != nil do lt.intensity = 1.0
			testing.expect(t, engine.scene_save(sc_b, p_base), "save base29")
		}
		asset_pipeline.asset_db_refresh()
		g_base_raw, ok_gb := engine.asset_db_get_guid(p_base)
		testing.expect(t, ok_gb, "guid base29")
		g_base := engine.Asset_GUID(g_base_raw)
		testing.expect(t, engine.scene_create_variant_file(p_base, p_var), "create var29")
		asset_pipeline.asset_db_refresh()
		g_var_raw, ok_gv := engine.asset_db_get_guid(p_var)
		testing.expect(t, ok_gv, "guid var29")
		g_var := engine.Asset_GUID(g_var_raw)

		// Open Variant `var29` top-level and add non-root `VarChild` under `SubA`, then save `var29`
		sc_v := engine.scene_load_single_path(p_var)
		testing.expect(t, sc_v != nil, "load var29")
		if sc_v != nil {
			tc.scene = sc_v
			suba := find_desc_29(&tc.world, engine.Transform_Handle(sc_v.root.handle), "SubA")
			_ = engine.transform_new("VarChild", suba)
			testing.expect(t, engine.scene_save(sc_v, p_var), "save var29 with VarChild")
		}
		// Now update Base `base29` (`intensity = 6.5`) while `sc_v` is still open AND propagate!
		{
			sc_b2 := engine.scene_new()
			engine.scene_ensure_root(sc_b2)
			// Save updated base via temp scene_load_additive or direct edit of base bytes -> simplest: load base additive, edit, save, unload
			if sc_be := engine.scene_load_additive_path(p_base); sc_be != nil {
				suba_b := find_desc_29(&tc.world, engine.Transform_Handle(sc_be.root.handle), "SubA")
				if _, ltb := engine.transform_get_comp(suba_b, engine.Light); ltb != nil {
					ltb.intensity = 6.5
				}
				testing.expect(t, engine.scene_save(sc_be, p_base), "save updated base29 intensity=6.5")
				engine.sm_scene_unload(sc_be)
			}
			engine.scene_destroy(sc_b2)
		}
		// Verify open root variant `sc_v` picked up `intensity = 6.5`, KEPT `VarChild` under `SubA`, and kept uncomposed base lid!
		if sc_v != nil {
			rh_v := engine.Transform_Handle(sc_v.root.handle)
			suba_v := find_desc_29(&tc.world, rh_v, "SubA")
			vc_v := find_desc_29(&tc.world, suba_v, "VarChild")
			_, ltv := engine.transform_get_comp(suba_v, engine.Light)
			suba_tr := engine.pool_get(&tc.world.transforms, engine.Handle(suba_v))
			testing.expectf(t, vc_v != {}, "open root variant must NOT lose non-root VarChild when Base is saved")
			testing.expectf(t, ltv != nil && abs(ltv.intensity - 6.5) < 1e-4,
				"open root variant must pick up updated Base intensity=6.5 (got %v)", ltv != nil ? ltv.intensity : -1.0)
			testing.expectf(t, suba_tr != nil && (u64(suba_tr.local_id) & (u64(1) << 63)) == 0,
				"open root variant SubA must keep uncomposed base Local_ID (no INSTANCE_LID_BIT)")
		}
		// Also verify a host scene instantiating `var29` updates immediately when Base `base29` is saved again (`intensity = 8.25`)!
		sc_host := engine.scene_new()
		engine.sm_scene_set_active(sc_host)
		engine.scene_ensure_root(sc_host)
		tc.scene = sc_host
		inst_v := engine.scene_instantiate_guid_nested(g_var, engine.Transform_Handle(sc_host.root.handle))
		if sc_be2 := engine.scene_load_additive_path(p_base); sc_be2 != nil {
			suba_b := find_desc_29(&tc.world, engine.Transform_Handle(sc_be2.root.handle), "SubA")
			if _, ltb := engine.transform_get_comp(suba_b, engine.Light); ltb != nil {
				ltb.intensity = 8.25
			}
			testing.expect(t, engine.scene_save(sc_be2, p_base), "save updated base29 intensity=8.25")
			engine.sm_scene_unload(sc_be2)
		}
		suba_h := find_desc_29(&tc.world, inst_v, "SubA")
		_, lth := engine.transform_get_comp(suba_h, engine.Light)
		testing.expectf(t, lth != nil && abs(lth.intensity - 8.25) < 1e-4,
			"host scene Variant instance must propagate Base save immediately (got %v)", lth != nil ? lth.intensity : -1.0)
		_ = g_base
	}

	// 4. Domain 4: Full-catalog `catalog.export_from` must NOT fail on uncompiled shader include libraries (`assets/shaders/lib/*.glsl`).
	{
		dir_cat :: "haati/tests/fixtures/_iter29_cat_tmp"
		dir_out :: "haati/tests/fixtures/_iter29_cat_out"
		_ = os.make_directory_all(dir_cat + "/assets/shaders/lib")
		defer {
			_remove_tree(dir_cat)
			_remove_tree(dir_out)
		}
		inc_file :: dir_cat + "/assets/shaders/lib/helper.glsl"
		_ = os.write_entire_file(inc_file, transmute([]u8)string("float helper_fn(float x) { return x * 2.0; }\n"))
		cat_in: catalog.File
		cat_in.version = catalog.VERSION
		cat_in.assets = make(map[string]catalog.Entry, 4, context.temp_allocator)
		cat_in.assets["11111111-1111-4111-8111-111111111111"] = catalog.Entry{
			path     = "assets/shaders/lib/helper.glsl",
			artifact = "",
		}
		cat_path := dir_cat + "/cat.bin"
		testing.expect(t, catalog.save(&cat_in, cat_path), "save iter29 test catalog")
		ok_exp := catalog.export_from(cat_path, dir_out, boot_scene = "", root = dir_cat)
		testing.expect(t, ok_exp, "full-catalog export must succeed cleanly when project contains assets/shaders/lib/*.glsl include libraries")
	}
}

@(test)
test_v01_iter30_critical_fixes :: proc(t: ^testing.T) {
	// 0. Domain 1 P1-1: Zeroed `ProceduralLocomotion` (`cleanup_ProceduralLocomotion` simulating Undo/WolfGuard restore)
	//    must recover valid `rest_pose` via `type_on_validate` so driven characters never collapse to `{0,0,0}`.
	{
		loco: crig.ProceduralLocomotion
		crig.reset_ProceduralLocomotion(&loco)
		crig.cleanup_ProceduralLocomotion(&loco)
		testing.expect(t, loco.rest_pose.pelvis_pos.y == 0, "cleanup zeroes transient rest_pose")
		engine.type_on_validate(.ProceduralLocomotion, &loco)
		testing.expectf(t, loco.rest_pose.pelvis_pos.y > 0.5 && loco.dynamics.initialized,
			"on_validate_ProceduralLocomotion must re-init rest_pose & dynamics (got pelvis_y=%v)", loco.rest_pose.pelvis_pos.y)
	}

	// 1. Domain 2 P0-1: Parser nesting guard must reject ALL 5 recursive-descent stack-overflow vectors
	//    (unary/pointer chains, slice/array prefix chains, `if/do` chains, `else if` chains, bracket depth)
	//    while cleanly accepting normal sequential `if {} else {}` blocks.
	{
		sb := strings.builder_make(0, 4096, context.temp_allocator)
		strings.write_string(&sb, "package p\nT :: ")
		for _ in 0 ..< 140 do strings.write_byte(&sb, '^')
		strings.write_string(&sb, "int\n")
		ex_ptr, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb))
		testing.expect(t, ex_ptr, "140 chained pointers `^^^...^int` must be rejected by parse depth guard")

		strings.builder_reset(&sb)
		strings.write_string(&sb, "package p\nf :: proc() { x := ")
		for _ in 0 ..< 140 do strings.write_byte(&sb, '-')
		strings.write_string(&sb, "1 }\n")
		ex_un, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb))
		testing.expect(t, ex_un, "140 chained unary `-` must be rejected by parse depth guard")

		strings.builder_reset(&sb)
		strings.write_string(&sb, "package p\nT :: ")
		for _ in 0 ..< 140 do strings.write_string(&sb, "[]")
		strings.write_string(&sb, "int\n")
		ex_sl, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb))
		testing.expect(t, ex_sl, "140 chained `[][]...[]int` slices must be rejected by parse depth guard")

		strings.builder_reset(&sb)
		strings.write_string(&sb, "package p\nf :: proc(a: bool) {\n\t")
		for _ in 0 ..< 140 do strings.write_string(&sb, "if a do ")
		strings.write_string(&sb, "return\n}\n")
		ex_do, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb))
		testing.expect(t, ex_do, "140 chained `if a do if a do ...` must be rejected by parse depth guard")

		strings.builder_reset(&sb)
		strings.write_string(&sb, "package p\nf :: proc(a: bool) {\n\tif a {}\n")
		for _ in 0 ..< 140 do strings.write_string(&sb, "\telse if a {}\n")
		strings.write_string(&sb, "}\n")
		ex_elif, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb))
		testing.expect(t, ex_elif, "140 chained `else if` branches must be rejected by parse depth guard")

		// Positive control: 150 independent sequential `if {} else {}` statements MUST NOT false-positive!
		strings.builder_reset(&sb)
		strings.write_string(&sb, "package p\nf :: proc(a: bool) {\n")
		for _ in 0 ..< 150 do strings.write_string(&sb, "\tif a {} else {}\n")
		strings.write_string(&sb, "}\n")
		ex_seq, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb))
		testing.expect(t, !ex_seq, "150 independent sequential `if {} else {}` statements must NOT false-positive")
	}

	// 2. Domain 2 P1-2, P1-3, P1-4, P1-6: Lifter omitted-self + enum/bitset bind_input + Delay_Timer State sync + VG_MAX_VARS validation
	{
		src_lift := `package game_scripts
import hot "haati:engine/hot_api"

My_State :: enum u8 { Ground, Air }
State :: struct {
	act: string,
	_delay_cap_9_1: f32 ` + "`hide`" + `,
	_delay_dur_9: f32 ` + "`hide`" + `,
}

On_Start :: proc(st: ^State, self: hot.Hot_Entity) {
	hot.bind_debug_key(KEY_F1, "On_Dbg")
	hot.bind_vector(true, "On_Look")
	hot.unbind_debug_key(KEY_F1)
	hot.bind_input(self, "Jump", "On_Jump", My_State.Ground, .Held)
}
`
		g: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g)
		_, lok := engine.vg_lift_odin_source_to_graph(&g, src_lift, "iter30_lift", context.temp_allocator)
		testing.expect(t, lok, "lifter must succeed on omitted-self and enum bind_input script")
		testing.expectf(t, len(g.variables) == 1 && g.variables[0].name == "act",
			"synthetic _delay_* fields must be skipped on lift (got %d vars)", len(g.variables))

		emitted, _ := vs.transpile_graph_to_odin(&g, context.temp_allocator)
		testing.expectf(t, strings.contains(emitted, `hot.bind_input(self, "Jump", "On_Jump", My_State.Ground, .Held)`),
			"polymorphic enum `hot.bind_input` must round-trip verbatim without pin-order corruption:\n%s", emitted)
		testing.expectf(t, !strings.contains(emitted, "hot.bind_debug_key(KEY_F1, \"On_Dbg\", ") || strings.contains(emitted, "hot.bind_debug_key(self, KEY_F1"),
			"omitted-self `hot.bind_debug_key(KEY_F1, ...)` must NOT place KEY_F1 into `self` pin:\n%s", emitted)

		// Validation must allow 64 variables (VG_MAX_VARS == 128) and reject > VG_MAX_VARS cleanly!
		g_cap: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_cap)
		for vi in 0 ..< 64 {
			append(&g_cap.variables, engine.VG_Var_Decl{name = fmt.aprintf("v_%d", vi), pin_type = .Float})
		}
		_, ok64 := vs.vg_validate_graph_for_compile(&g_cap, context.temp_allocator)
		testing.expect(t, ok64, "64 state variables must pass compile validation (VG_MAX_VARS=128)")
		for vi in 64 ..< (engine.VG_MAX_VARS + 1) {
			append(&g_cap.variables, engine.VG_Var_Decl{name = fmt.aprintf("v_%d", vi), pin_type = .Float})
		}
		err_over, ok_over := vs.vg_validate_graph_for_compile(&g_cap, context.temp_allocator)
		testing.expectf(t, !ok_over && len(err_over) > 0, "exceeding VG_MAX_VARS must fail compile validation instead of silently dropping vars")
	}

	// 3. Domain 3 P1-1: Odin Intel semantic rename must respect `using` param/local/stmt shadowing AND rename bare `using` field sites!
	{
		src_using := `package test_pkg

state: int = 0

Actor :: struct {
	state: int,
}

tick_param :: proc(using a: ^Actor) {
	state = 1
}

tick_stmt :: proc(a: ^Actor) {
	state := 10
	{
		using a
		state = 2
	}
	state = 3
}

use_global :: proc() {
	state = 99
}
`
		doc: intel.Document
		testing.expect(t, intel.document_init(&doc, "C:/virtual/iter30_using.odin", context.allocator), "doc init")
		defer intel.document_destroy(&doc, context.allocator)
		_ = intel.document_update(&doc, src_using, 1)

		off_glob := strings.index(src_using, "state = 99")
		plan_g, ok_g := intel.plan_workspace_rename(&doc, nil, nil, off_glob, "game_state", nil, nil, context.temp_allocator)
		testing.expect(t, ok_g && plan_g.files_touched == 1, "package global rename plan must succeed")
		testing.expectf(t, plan_g.total_edits == 2,
			"global `state` rename must touch exactly 2 sites (decl + use_global), NEVER `using a` field sites (got %d)", plan_g.total_edits)

		off_loc := strings.index(src_using, "state := 10")
		plan_l, ok_l := intel.plan_workspace_rename(&doc, nil, nil, off_loc, "local_st", nil, nil, context.temp_allocator)
		testing.expect(t, ok_l && plan_l.files_touched == 1, "local rename plan must succeed")
		testing.expectf(t, plan_l.total_edits == 2,
			"local `state` rename must touch exactly 2 sites (decl + `state = 3`), NEVER `{ using a; state = 2 }` (got %d)", plan_l.total_edits)

		off_u := strings.index(src_using, "state = 1")
		plan_u, ok_u := intel.plan_workspace_rename(&doc, nil, nil, off_u, "hp_state", nil, nil, context.temp_allocator)
		testing.expect(t, ok_u && plan_u.files_touched == 1, "bare `using` field rename plan must succeed")
		testing.expectf(t, plan_u.total_edits == 3,
			"bare `using` field rename must hit exactly 3 sites (struct field + `state = 1` + `state = 2`, got %d)", plan_u.total_edits)
	}

	// 4. Domain 3 P0-2 & P0-3:
	//    (a) Nested prefab (`Weapon`) attached under another prefab instance (`Char`): Save#1 -> Reload#1 -> Save#2 -> Reload#2 idempotency!
	//    (b) Unsaved Added_Object under `nested_owned` child + unsaved edits to Added_Component survive Base Prefab save propagation AND Apply!
	{
		dir30 :: "haati/tests/fixtures/_iter30_prefab_tmp"
		_ = os.make_directory_all(dir30)
		defer {
			_remove_tree(dir30)
			engine.asset_db_shutdown()
		}
		engine.asset_db_init(dir30)

		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}

		find_desc_30 :: proc(w: ^engine.World, root: engine.Transform_Handle, name: string) -> engine.Transform_Handle {
			if root == {} || !engine.pool_valid(&w.transforms, engine.Handle(root)) do return {}
			tr := engine.pool_get(&w.transforms, engine.Handle(root))
			if tr == nil do return {}
			if tr.name == name do return root
			for ch in tr.children {
				if f := find_desc_30(w, engine.Transform_Handle(ch.handle), name); f != {} do return f
			}
			return {}
		}

		// Create `Weapon.scene` (child `Blade`)
		p_weap :: dir30 + "/Weapon.scene"
		{
			sc_w := engine.scene_new()
			engine.scene_ensure_root(sc_w)
			tc.scene = sc_w
			_ = engine.transform_new("Blade", engine.Transform_Handle(sc_w.root.handle))
			testing.expect(t, engine.scene_save(sc_w, p_weap), "save Weapon.scene")
			engine.scene_destroy(sc_w)
		}
		// Create `Char.scene` (child `Hand` with Light intensity=1.0)
		p_char :: dir30 + "/Char.scene"
		{
			sc_c := engine.scene_new()
			engine.scene_ensure_root(sc_c)
			tc.scene = sc_c
			hand := engine.transform_new("Hand", engine.Transform_Handle(sc_c.root.handle))
			_, lt := engine.transform_get_or_add_comp(hand, engine.Light)
			if lt != nil do lt.intensity = 1.0
			testing.expect(t, engine.scene_save(sc_c, p_char), "save Char.scene")
			engine.scene_destroy(sc_c)
		}
		asset_pipeline.asset_db_refresh()
		g_weap_raw, ok_gw := engine.asset_db_get_guid(p_weap)
		g_char_raw, ok_gc := engine.asset_db_get_guid(p_char)
		testing.expect(t, ok_gw && ok_gc, "resolve Weapon & Char prefab GUIDs")
		g_weap := engine.Asset_GUID(g_weap_raw)
		g_char := engine.Asset_GUID(g_char_raw)

		// Create Level scene hosting `CharInst`, attach `Weapon` under `CharInst`'s `Hand`, Save#1 -> Reload#1 -> Save#2 -> Reload#2!
		p_lvl :: dir30 + "/Level.scene"
		{
			sc_l := engine.scene_new()
			engine.sm_scene_set_active(sc_l)
			engine.scene_ensure_root(sc_l)
			tc.scene = sc_l
			char_inst := engine.scene_instantiate_guid_nested(g_char, engine.Transform_Handle(sc_l.root.handle))
			hand_l := find_desc_30(&tc.world, char_inst, "Hand")
			testing.expect(t, hand_l != {}, "CharInst must materialize Hand")
			weap_inst := engine.scene_instantiate_guid_nested(g_weap, hand_l)
			testing.expect(t, weap_inst != {}, "attach Weapon under Hand")
			testing.expect(t, find_desc_30(&tc.world, weap_inst, "Blade") != {}, "Weapon must materialize Blade")
			testing.expect(t, engine.scene_save(sc_l, p_lvl), "Save #1 Level.scene")
			engine.sm_scene_unload(sc_l)
		}

		// Reload #1
		sc_r1 := engine.scene_load_single_path(p_lvl)
		testing.expect(t, sc_r1 != nil, "Reload #1 Level.scene")
		if sc_r1 != nil {
			tc.scene = sc_r1
			blade_r1 := find_desc_30(&tc.world, engine.Transform_Handle(sc_r1.root.handle), "Blade")
			testing.expect(t, blade_r1 != {}, "Reload #1 must still materialize Weapon->Blade attached under Char->Hand")
			testing.expect(t, engine.scene_save(sc_r1, p_lvl), "Save #2 Level.scene")
		}
		// Reload #2 (verifies Save #2 did NOT prune ns_weapon as an orphan!)
		sc_r2 := engine.scene_load_single_path(p_lvl)
		testing.expect(t, sc_r2 != nil, "Reload #2 Level.scene")
		if sc_r2 != nil {
			tc.scene = sc_r2
			blade_r2 := find_desc_30(&tc.world, engine.Transform_Handle(sc_r2.root.handle), "Blade")
			testing.expect(t, blade_r2 != {}, "Reload #2 must stay idempotent and keep Weapon->Blade intact")

			// Now test P0-3: add UNSAVED child `UnsavedGem` under `Hand` (`nested_owned`) AND add + edit an `Added_Component`
			// (`Light` intensity=9.75) on `CharInst`, then save `Char.scene` (Base propagation) -> BOTH must survive!
			hand_r2 := find_desc_30(&tc.world, engine.Transform_Handle(sc_r2.root.handle), "Hand")
			_ = engine.transform_new("UnsavedGem", hand_r2)
			char_host := engine.Transform_Handle(engine.pool_get(&tc.world.transforms, engine.Handle(hand_r2)).parent.handle)
			_, added_lt := engine.transform_get_or_add_comp(char_host, engine.Light)
			if added_lt != nil do added_lt.intensity = 1.0
			char_tr := engine.pool_get(&tc.world.transforms, engine.Handle(char_host))
			lt_guid := uuid.to_string_allocated(engine.component_registry[engine.TypeKey.Light].type_guid, context.temp_allocator)
			_, _ = engine.nested_scene_record_component_added(sc_r2, char_host, char_tr.local_id, added_lt.local_id, lt_guid, added_lt, typeid_of(engine.Light))
			// Edit added component AFTER initial record (unsaved live edit!)
			added_lt.intensity = 9.75

			// Save updated `Char.scene` (`Hand` Light intensity = 4.25) -> triggers `_propagate_prefab_save`
			if sc_ce := engine.scene_load_additive_path(p_char); sc_ce != nil {
				hc := find_desc_30(&tc.world, engine.Transform_Handle(sc_ce.root.handle), "Hand")
				if _, ltc := engine.transform_get_comp(hc, engine.Light); ltc != nil {
					ltc.intensity = 4.25
				}
				testing.expect(t, engine.scene_save(sc_ce, p_char), "save updated Char.scene")
				engine.sm_scene_unload(sc_ce)
			}

			gem_after := find_desc_30(&tc.world, engine.Transform_Handle(sc_r2.root.handle), "UnsavedGem")
			testing.expect(t, gem_after != {}, "unsaved Added_Object `UnsavedGem` under nested_owned `Hand` must survive Base Prefab save propagation")
			_, lt_after := engine.transform_get_comp(char_host, engine.Light)
			testing.expectf(t, lt_after != nil && abs(lt_after.intensity - 9.75) < 1e-4,
				"unsaved edit (9.75) on Added_Component must survive Base Prefab save propagation (got %v)", lt_after != nil ? lt_after.intensity : -1.0)
			// Verify Apply to Prefab bakes the FRESH edited value (9.75), NOT the stale default (1.0)!
			if ns_c := engine.scene_find_nested_scene_for_host(sc_r2, char_host); ns_c != nil {
				entries := engine.nested_scene_list_overrides(sc_r2, ns_c)
				which := make(map[int]bool, 2, context.temp_allocator)
				for e, ei in entries {
					if e.kind == .Added_Component {
						which[ei] = true
					}
				}
				testing.expect(t, len(which) > 0, "Added_Component must appear in overrides list")
				testing.expect(t, engine.nested_scene_apply_entries(sc_r2, char_host, g_char, entries, &which), "Apply Added_Component to Char.scene")
				_, lt_applied := engine.transform_get_comp(char_host, engine.Light)
				testing.expectf(t, lt_applied != nil && abs(lt_applied.intensity - 9.75) < 1e-4,
					"Apply to Prefab must bake FRESH edited value 9.75 into Char.scene (got %v)", lt_applied != nil ? lt_applied.intensity : -1.0)
			}
		}
	}

	// 5. Domain 4 P1-1: `catalog.stage_runtime_extras` must stage Tier-2 EngineSettings while keeping project_overrides.json
	//    and skipping editor-only tabs (`mcp.json`, `file_explorer.json`) and `_defaults_backdrop/`.
	{
		root30 :: "haati/tests/fixtures/_iter30_stage_tmp"
		proj30 :: root30 + "/proj"
		eng30  :: root30 + "/eng_settings"
		out30  :: root30 + "/out_data"
		_ = os.make_directory_all(proj30 + "/ProjectSettings")
		_ = os.make_directory_all(eng30 + "/_defaults_backdrop")
		defer _remove_tree(root30)

		_ = os.write_entire_file(proj30 + "/ProjectSettings/physics_3d.json", transmute([]u8)string(`{"gravity_y": -9.81}`))
		_ = os.write_entire_file(proj30 + "/ProjectSettings/project_overrides.json", transmute([]u8)string(`{"Physics 3D": {"solver_iterations": 12}}`))
		_ = os.write_entire_file(eng30 + "/physics_3d.json", transmute([]u8)string(`{"gravity_y": -20.0}`))
		_ = os.write_entire_file(eng30 + "/mcp.json", transmute([]u8)string(`{"enabled": true}`))
		_ = os.write_entire_file(eng30 + "/_defaults_backdrop/physics_3d.json", transmute([]u8)string(`{"gravity_y": -9.81}`))

		ok_st := catalog.stage_runtime_extras(proj30, out30, true, engine_settings_dir = eng30)
		testing.expect(t, ok_st, "stage_runtime_extras with Tier-2 engine_settings_dir must succeed")
		phys_bytes, perr := os.read_entire_file(out30 + "/ProjectSettings/physics_3d.json", context.temp_allocator)
		testing.expectf(t, perr == nil && strings.contains(string(phys_bytes), "-20.0"),
			"staged physics_3d.json must receive authoritative Tier-2 value (-20.0), got: %s", string(phys_bytes))
		ovr_bytes, oerr := os.read_entire_file(out30 + "/ProjectSettings/project_overrides.json", context.temp_allocator)
		testing.expectf(t, oerr == nil && strings.contains(string(ovr_bytes), "solver_iterations"),
			"staged project_overrides.json must be preserved for standalone runtime Tier-3 overlay")
		testing.expect(t, !os.exists(out30 + "/ProjectSettings/mcp.json"), "editor-only mcp.json must NOT be staged into game data")
		testing.expect(t, !os.exists(out30 + "/ProjectSettings/_defaults_backdrop"), "_defaults_backdrop must NOT be staged into game data")
	}
}

// Loop 31 Critical Regression Suite across all 4 domains:
//  1) D1: physics_sdf world AABB refresh on SI & XPBD + cascade-wake stack collision,
//  2) D2: _b3_r_str bit-63 OOB guard, odin_scan `"\\\n` & right-recursive guards, lossless deep if/else-if lifting,
//         default_f32_list & var metadata round-trip + hot_api default tag parsing, Blueprint self-destroy lifetime safety,
//         and cross-entity WolfGuard fault isolation,
//  3) D3: crash_journal unrecoverable-zone guard on sandbox_trigger_custom_fault, odin_intel Selector_Call_Expr & Attribute
//         safety on rename, missing-prefab override preservation, and scene_duplicate_subtree LID remapping on additions,
//  4) D4: unfocused single-window VSync background throttle guard.
@(test)
test_v01_iter31_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. D1: physics_sdf SI & XPBD must refresh world AABBs after integrating motion,
	//    and waking a sleeping body via projectile must collide against static floor/stack on the same step.
	{
		for use_si in ([2]bool{true, false}) {
			cfg := sdf.sdf_fast_config()
			cfg.use_linearized_solver = use_si
			cfg.gravity = {0, -9.81, 0}
			w_p := sdf.sdf_world_create(cfg)
			defer sdf.sdf_world_destroy(w_p)

			_ = sdf.sdf_add_box(w_p, {0, -0.5, 0}, {10, 0.5, 10}, body_type = .Static)
			b_idx := sdf.sdf_add_box(w_p, {0, 5.0, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
			w_p.bodies[b_idx].vel = {25.0, 0.0, 0.0}
			sdf.sdf_world_step(w_p, 0.1)
			b_now := w_p.bodies[b_idx]
			testing.expectf(t,
				b_now.world_aabb_min.x <= b_now.pos.x - 0.4 && b_now.world_aabb_max.x >= b_now.pos.x + 0.4,
				"solver(SI=%v) must refresh world_aabb after integration (pos.x=%.2f, aabb=[%.2f, %.2f])",
				use_si, b_now.pos.x, b_now.world_aabb_min.x, b_now.world_aabb_max.x)
		}

		// Cascade-wake SI test: sleeping box resting on static floor struck downward by fast projectile
		cfg_si := sdf.sdf_fast_config()
		cfg_si.use_linearized_solver = true
		cfg_si.gravity = {0, -9.81, 0}
		w_si := sdf.sdf_world_create(cfg_si)
		defer sdf.sdf_world_destroy(w_si)
		_ = sdf.sdf_add_box(w_si, {0, -0.5, 0}, {10, 0.5, 10}, body_type = .Static)
		sleep_i := sdf.sdf_add_box(w_si, {0, 0.49, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		w_si.bodies[sleep_i].sleeping = true
		w_si.bodies[sleep_i].sleep_timer = 10.0
		proj_i := sdf.sdf_add_box(w_si, {0, 1.45, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		w_si.bodies[proj_i].vel = {0, -25.0, 0}
		sdf.sdf_world_step(w_si, 1.0 / 60.0)
		testing.expect(t, !w_si.bodies[sleep_i].sleeping, "sleeping body struck by projectile must wake")
		testing.expectf(t, w_si.bodies[sleep_i].pos.y >= 0.35,
			"woken box on floor must collide with static floor on wake step (got y=%.3f)", w_si.bodies[sleep_i].pos.y)
	}

	// 2a. D2 P0-2: malformed .bodin V3 string index with bit-63 set must fail cleanly without OOB panic.
	{
		g_bad: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_bad)
		// Construct a valid BDN3 header + checksum whose first string index (graph name) is 0x8000_0000_0000_0001.
		pay := make([dynamic]u8, 0, 32, context.temp_allocator)
		append(&pay, 0) // str_cnt = 0
		// uvarint for 0x8000_0000_0000_0001 (10 bytes: 0x81, 0x80*8, 0x80? -> bit63 = 1 -> 9 bytes of 0x80.. + 0x01 at bit 63)
		v := u64(0x8000_0000_0000_0001)
		for {
			b := u8(v & 0x7F)
			v >>= 7
			if v != 0 {
				append(&pay, b | 0x80)
			} else {
				append(&pay, b)
				break
			}
		}
		// FNV-1a 64 checksum
		h := u64(0xcbf29ce484222325)
		for b in pay {
			h ~= u64(b)
			h *= 0x100000001b3
		}
		pkt := make([dynamic]u8, 0, 20 + len(pay), context.temp_allocator)
		append(&pkt, 'B', 'D', 'N', '3', 3, 0, 0, 0)
		pl_b: [4]u8
		endian.put_u32(pl_b[:], .Little, u32(len(pay)))
		append(&pkt, ..pl_b[:])
		ck_b: [8]u8
		endian.put_u64(ck_b[:], .Little, h)
		append(&pkt, ..ck_b[:])
		append(&pkt, ..pay[:])
		_, _, _, ok_b3 := engine.vg_parse_bodin_sidecar(&g_bad, pkt[:])
		testing.expect(t, !ok_b3, "bit-63 string index in BDN3 sidecar must be rejected cleanly without panic")
	}

	// 2b. D2 P0-3: odin_exceeds_parse_nesting_depth catches `"\\\n`, `?`, `or_else`, inline `if`, `->`, and `map[...]`
	{
		sb_esc := strings.builder_make(0, 256, context.temp_allocator)
		strings.write_string(&sb_esc, "package p\nx := \"\\\n")
		for _ in 0 ..< 110 do strings.write_byte(&sb_esc, '(')
		for _ in 0 ..< 110 do strings.write_byte(&sb_esc, ')')
		ex_esc, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb_esc))
		testing.expect(t, ex_esc, "escape before newline inside string must not blind nesting scanner")

		sb_map := strings.builder_make(0, 1024, context.temp_allocator)
		strings.write_string(&sb_map, "package p\nT :: ")
		for _ in 0 ..< 60 do strings.write_string(&sb_map, "map[int]")
		strings.write_string(&sb_map, "int\n")
		ex_map, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb_map))
		testing.expect(t, ex_map, "chained map[int]map[int]... must trip nesting guard")

		sb_tern := strings.builder_make(0, 1024, context.temp_allocator)
		strings.write_string(&sb_tern, "package p\nf :: proc() { x := ")
		for _ in 0 ..< 105 do strings.write_string(&sb_tern, "a ? b : ")
		strings.write_string(&sb_tern, "c }\n")
		ex_tern, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb_tern))
		testing.expect(t, ex_tern, "chained ternary `?` must trip nesting guard")

		sb_or := strings.builder_make(0, 1024, context.temp_allocator)
		strings.write_string(&sb_or, "package p\nf :: proc() { x := a")
		for _ in 0 ..< 105 do strings.write_string(&sb_or, " or_else b")
		strings.write_string(&sb_or, " }\n")
		ex_or, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb_or))
		testing.expect(t, ex_or, "chained `or_else` must trip nesting guard")

		sb_arr := strings.builder_make(0, 1024, context.temp_allocator)
		strings.write_string(&sb_arr, "package p\nF :: ")
		for _ in 0 ..< 105 do strings.write_string(&sb_arr, "proc() -> ")
		strings.write_string(&sb_arr, "int\n")
		ex_arr, _, _ := core.odin_exceeds_parse_nesting_depth(strings.to_string(sb_arr))
		testing.expect(t, ex_arr, "chained `proc() ->` must trip nesting guard")
	}

	// 2c. D2 P0-4: lifter must NOT drop >12-branch `else if` or >12-deep nested `if` statements!
	{
		sb_deep := strings.builder_make(0, 2048, context.temp_allocator)
		strings.write_string(&sb_deep, "package deep_lift\nState :: struct { x: i32 }\n@(event = \"init\")\non_init :: proc(st: ^State) {\n")
		for i in 0 ..< 16 {
			if i == 0 {
				fmt.sbprintf(&sb_deep, "\tif st.x == %d {{ st.x = %d }}\n", i, 100 + i)
			} else {
				fmt.sbprintf(&sb_deep, "\telse if st.x == %d {{ st.x = %d }}\n", i, 100 + i)
			}
		}
		strings.write_string(&sb_deep, "\telse { st.x = 999 }\n")
		// Also 15-deep nested if with sentinel statement at depth 15
		for _ in 0 ..< 15 {
			strings.write_string(&sb_deep, "\tif st.x > 0 {\n")
		}
		strings.write_string(&sb_deep, "\tst.x = 7777\n")
		for _ in 0 ..< 15 {
			strings.write_string(&sb_deep, "\t}\n")
		}
		strings.write_string(&sb_deep, "}\n")

		g_d: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_d)
		_, ok_d := engine.vg_lift_odin_source_to_graph(&g_d, strings.to_string(sb_deep), "deep_lift", context.temp_allocator)
		testing.expect(t, ok_d, "deep if/else-if Odin file must lift cleanly")
		emitted_d := vs.transpile_graph_to_clean_v2_odin(&g_d, "", context.temp_allocator)
		testing.expect(t, strings.contains(emitted_d, "999"), "16-branch else-if final `else` (999) must not be dropped")
		testing.expect(t, strings.contains(emitted_d, "7777"), "15-deep nested if sentinel (7777) must be preserved losslessly")
	}

	// 2d. D2 P1-3: default_f32_list + variable metadata survive `.odin` round-trip & `.bodin` overlay,
	//     and `hot.build_state_schema` parses `default:"1.5,2.5,3.5"` on `[3]f32`!
	{
		g_v: engine.Visual_Graph
		g_v.name = strings.clone("var_meta_31")
		defer engine.vg_destroy_graph(&g_v)
		vd := engine.VG_Var_Decl{
			name              = strings.clone("weights"),
			pin_type          = .Float,
			container_kind    = .Fixed_Array,
			is_array          = true,
			array_count       = 5,
			instance_editable = true,
			slider_min        = 0.25,
			slider_max        = 4.5,
			category          = strings.clone("Tuning"),
			tooltip_text      = strings.clone("Blend weights"),
		}
		append(&vd.default_f32_list, 1.5, 2.5, 3.5, 4.5, 5.5)
		append(&g_v.variables, vd)

		odin_s := vs.transpile_graph_to_clean_v2_odin(&g_v, "", context.temp_allocator)
		testing.expectf(t, strings.contains(odin_s, `default:"1.5,2.5,3.5,4.5,5.5"`),
			"transpiler must emit default_f32_list struct tag, got:\n%s", odin_s)

		g_relift: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_relift)
		_, ok_rl := engine.vg_lift_odin_source_to_graph(&g_relift, odin_s, "var_meta_31", context.temp_allocator)
		testing.expect(t, ok_rl, "re-lift weights struct")
		testing.expectf(t, len(g_relift.variables) == 1 && len(g_relift.variables[0].default_f32_list) == 5 &&
			abs(g_relift.variables[0].default_f32_list[1] - 2.5) < 1e-4 &&
			abs(g_relift.variables[0].default_f32_list[4] - 5.5) < 1e-4,
			"clean .odin re-lift must preserve default_f32_list")

		// Apply `.bodin` sidecar overlay -> slider_min/max, category, tooltip_text restored!
		sidecar := engine.vg_serialize_bodin_v3(&g_v, [2]f32{}, 1.0, 0, context.temp_allocator)
		_, _, _, ov_ok := engine.vg_apply_bodin_v2_layout_overlay(&g_relift, string(sidecar))
		testing.expect(t, ov_ok, "overlay must apply")
		testing.expectf(t,
			abs(g_relift.variables[0].slider_min - 0.25) < 1e-4 &&
			abs(g_relift.variables[0].slider_max - 4.5) < 1e-4 &&
			g_relift.variables[0].category == "Tuning" &&
			g_relift.variables[0].tooltip_text == "Blend weights",
			"variable UI metadata must survive re-lift + overlay")

		_Iter31_Arr_State :: struct {
			weights: [3]f32 `default:"1.5,2.5,3.5"`,
		}
		fdescs: [4]hot.Hot_State_Field_Desc
		nbufs: [4][64]byte
		sbuf: [64]byte
		sch, _ := hot.build_state_schema(_Iter31_Arr_State, fdescs[:], nbufs[:], sbuf[:])
		testing.expect(t, sch.field_count == 1 && fdescs[0].has_default, "[3]f32 default tag must parse in build_state_schema")
		w_out := (cast(^[3]f32)&fdescs[0].default_bytes[0])^
		testing.expectf(t, abs(w_out[0] - 1.5) < 1e-4 && abs(w_out[1] - 2.5) < 1e-4 && abs(w_out[2] - 3.5) < 1e-4,
			"parsed [3]f32 default bytes must be {1.5, 2.5, 3.5}, got %v", w_out)
	}

	// 2e. D2 P0-1 & P1-2: Blueprint self-destroy (`.Destroy_Entity(self)`) has zero UAF & zero leaks,
	//     and cross-entity WolfGuard fault (`A -> B` faults) quarantines ONLY B while leaving A healthy!
	{
		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}
		engine.visual_script_reset_runtime_state()
		defer engine.visual_script_reset_runtime_state()

		// Self-destroy test
		g_sd: engine.Visual_Graph
		g_sd.name = strings.clone("self_destroy_31")
		defer engine.vg_destroy_graph(&g_sd)
		ev_uid := engine.vg_add_node(&g_sd, .Event_Init, {})
		ds_uid := engine.vg_add_node(&g_sd, .Destroy_Entity, {})
		append(&g_sd.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 0, to_uid = ds_uid, to_pin = 0})
		e_sd := engine.transform_new("SelfDestruct", engine.Transform_Handle(tc.scene.root.handle))
		bb_sd := engine.visual_script_get_or_init_live_bb(e_sd, &g_sd, nil)
		testing.expect(t, bb_sd != nil, "self-destroy entity blackboard initialized")
		engine.vg_eval_event_live(&g_sd, bb_sd, e_sd, 1.0 / 60.0, .Event_Init)
		testing.expect(t, !engine.pool_valid(&tc.world.transforms, engine.Handle(e_sd)),
			"self-destroy entity must be cleanly destroyed with zero UAF")

		// Cross-entity nested fault isolation (`A` broadcasts synchronous delegate -> `B` hits infinite loop / WolfGuard longjmp!)
		g_a: engine.Visual_Graph
		g_a.name = strings.clone("caller_a_31")
		defer engine.vg_destroy_graph(&g_a)
		a_ev := engine.vg_add_node(&g_a, .Event_Init, {})
		a_br := engine.vg_add_node(&g_a, .Delegate_Broadcast, {}, "OnIter31Fault")
		append(&g_a.wires, engine.VG_Wire{from_uid = a_ev, from_pin = 0, to_uid = a_br, to_pin = 0})

		g_b: engine.Visual_Graph
		g_b.name = strings.clone("faulting_b_31")
		defer engine.vg_destroy_graph(&g_b)
		append(&g_b.variables, engine.VG_Var_Decl{name = strings.clone("n"), pin_type = .Int})
		b_ev := engine.vg_add_node(&g_b, .Custom_Proc_Entry, {}, "on_b_fault")
		b_lp := engine.vg_add_node(&g_b, .For_Loop, {})
		if bln := engine.vg_find_node(&g_b, b_lp); bln != nil {
			engine.vg_configure_for_loop(&g_b, bln, .Condition, "")
			if len(bln.inputs) > 1 do bln.inputs[1].default_bool = true
		}
		b_set := engine.vg_add_node(&g_b, .Set_Variable, {}, "n")
		// Output pin 1 on Custom_Proc_Entry is Exec; pin 0 on For_Loop is Loop Body.
		append(&g_b.wires,
			engine.VG_Wire{from_uid = b_ev, from_pin = 1, to_uid = b_lp,  to_pin = 0},
			engine.VG_Wire{from_uid = b_lp, from_pin = 0, to_uid = b_set, to_pin = 0},
		)
		engine.vg_vm_set_hang_timeout_ms(10.0)
		defer engine.vg_vm_set_hang_timeout_ms(1200.0)

		e_a := engine.transform_new("CallerA", engine.Transform_Handle(tc.scene.root.handle))
		e_b := engine.transform_new("CalleeB", engine.Transform_Handle(tc.scene.root.handle))
		bb_a := engine.visual_script_get_or_init_live_bb(e_a, &g_a, nil)
		bb_b := engine.visual_script_get_or_init_live_bb(e_b, &g_b, nil)

		@(static) _iter31_b_g:  ^engine.Visual_Graph
		@(static) _iter31_b_bb: ^engine.VG_Runtime_Blackboard
		@(static) _iter31_b_th: engine.Transform_Handle
		_iter31_b_g  = &g_b
		_iter31_b_bb = bb_b
		_iter31_b_th = e_b
		prev_cb_hook := engine.visual_script_live_callback_hook
		engine.visual_script_live_callback_hook = proc(tH: engine.Transform_Handle, node_uid: int, proc_name: string, dt: f32, payload_f32: f32, payload_v2: [2]f32, pressed: bool) -> bool {
			_ = node_uid
			if tH == _iter31_b_th && _iter31_b_g != nil && _iter31_b_bb != nil {
				return engine.vg_eval_custom_proc_live(_iter31_b_g, _iter31_b_bb, tH, dt, proc_name, payload_f32, payload_v2, pressed)
			}
			return false
		}
		defer {
			engine.visual_script_live_callback_hook = prev_cb_hook
			_iter31_b_g  = nil
			_iter31_b_bb = nil
			_iter31_b_th = {}
		}
		engine.visual_script_bind_custom_delegate_runtime(e_a, "OnIter31Fault", "on_b_fault", b_ev, e_b)

		engine.vg_eval_event_live(&g_a, bb_a, e_a, 1.0 / 60.0, .Event_Init)
		testing.expectf(t, bb_a.loop_fuse_tripped_uid == 0,
			"innocent caller Entity A must NOT be quarantined when callee B faults (got uid=%d)", bb_a.loop_fuse_tripped_uid)
		testing.expectf(t, bb_b.loop_fuse_tripped_uid != 0,
			"faulting callee Entity B must be quarantined (got uid=%d)", bb_b.loop_fuse_tripped_uid)
		testing.expectf(t, g_b.vm_prog == nil || g_b.vm_prog.exec_depth == 0,
			"unwound callee B vm_prog.exec_depth must be restored to 0 (got %d)", g_b.vm_prog != nil ? g_b.vm_prog.exec_depth : 0)
	}

	// 3a. D3 P0-1: `sandbox_trigger_custom_fault` must refuse to longjmp inside `enter_unrecoverable_zone()`!
	{
		_Iter31_Unrec_Ctx :: struct {
			triggered_inside: bool,
		}
		uctx: _Iter31_Unrec_Ctx
		_, ok_u := crash_journal.sandbox_exec(proc "c" (arg: rawptr) {
			context = runtime.default_context()
			c := cast(^_Iter31_Unrec_Ctx)arg
			crash_journal.enter_unrecoverable_zone()
			defer crash_journal.leave_unrecoverable_zone()
			c.triggered_inside = crash_journal.sandbox_trigger_custom_fault(1, "blocked", "test.odin", "test", 1)
		}, &uctx)
		testing.expect(t, ok_u && !uctx.triggered_inside && !crash_journal.in_unrecoverable_zone(),
			"sandbox_trigger_custom_fault must return false inside unrecoverable zone without leaking zone depth")
	}

	// 3b. D3 P1-1: `odin_intel` rename must ignore `obj->run()` method call and `@(init)` / `@(private = "file")` attrs!
	{
		src_i := `package intel_31

VTable :: struct {
	run: proc(self: ^VTable),
}

@(init)
init :: proc() {}

@(private = "file")
private :: proc() {}

run :: proc(obj: ^VTable) {
	obj->run()
	run(obj)
}
`
		doc: intel.Document
		testing.expect(t, intel.document_init(&doc, "C:/virtual/iter31_intel.odin", context.allocator), "doc init")
		defer intel.document_destroy(&doc, context.allocator)
		_ = intel.document_update(&doc, src_i, 1)

		// Rename package proc `run` -> must hit `run :: proc` and `run(obj)`, NEVER `obj->run()`!
		off_run := strings.index(src_i, "\nrun :: proc") + 1
		plan_run, ok_run := intel.plan_workspace_rename(&doc, nil, nil, off_run, "execute", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_run && plan_run.total_edits == 2,
			"renaming `run` must match exactly 2 sites (decl + recursive call, NOT obj->run()), got %d", plan_run.total_edits)

		// Rename package proc `init` -> must hit `init :: proc`, NEVER `@(init)`!
		off_init := strings.index(src_i, "\ninit :: proc") + 1
		plan_init, ok_init := intel.plan_workspace_rename(&doc, nil, nil, off_init, "boot_fn", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_init && plan_init.total_edits == 1,
			"renaming `init` must match 1 site (decl only, NOT @(init)), got %d", plan_init.total_edits)

		// Rename package proc `private` -> must hit `private :: proc`, NEVER `@(private = "file")`!
		off_priv := strings.index(src_i, "\nprivate :: proc") + 1
		plan_priv, ok_priv := intel.plan_workspace_rename(&doc, nil, nil, off_priv, "hidden_fn", nil, nil, context.temp_allocator)
		testing.expectf(t, ok_priv && plan_priv.total_edits == 1,
			"renaming `private` must match 1 site (decl only, NOT @(private = \"file\")), got %d", plan_priv.total_edits)
	}

	// 3c. D3 P0-2 & P0-3: missing prefab save preserves structural overrides, and `scene_duplicate_subtree`
	//     syncs & remaps `added_objects` / `added_components` LIDs so duplicated instances never collide!
	{
		root31 :: "haati/tests/fixtures/_iter31_prefab_tmp"
		_ = os.make_directory_all(root31)
		defer {
			_remove_tree(root31)
			engine.asset_db_shutdown()
		}
		engine.asset_db_init(root31)

		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}

		p_base := root31 + "/Base.scene"
		p_host := root31 + "/Host.scene"
		{
			sc_b := engine.scene_new()
			engine.sm_scene_set_active(sc_b)
			engine.scene_ensure_root(sc_b)
			tc.scene = sc_b
			_ = engine.transform_new("Socket", engine.Transform_Handle(sc_b.root.handle))
			testing.expect(t, engine.scene_save(sc_b, p_base), "save Base.scene")
		}
		asset_pipeline.asset_db_refresh()
		g_base_raw, ok_gb := engine.asset_db_get_guid(p_base)
		testing.expect(t, ok_gb, "guid Base.scene")
		g_base := engine.Asset_GUID(g_base_raw)

		find_desc_31 :: proc(w: ^engine.World, root: engine.Transform_Handle, name: string) -> engine.Transform_Handle {
			if root == {} || !engine.pool_valid(&w.transforms, engine.Handle(root)) do return {}
			tr := engine.pool_get(&w.transforms, engine.Handle(root))
			if tr == nil do return {}
			if tr.name == name do return root
			for ch in tr.children {
				if hit := find_desc_31(w, engine.Transform_Handle(ch.handle), name); hit != {} do return hit
			}
			return {}
		}

		sc_h := engine.scene_new()
		engine.sm_scene_set_active(sc_h)
		engine.scene_ensure_root(sc_h)
		tc.scene = sc_h
		inst_a := engine.scene_instantiate_guid_nested(g_base, engine.Transform_Handle(sc_h.root.handle))
		sock_a := find_desc_31(&tc.world, inst_a, "Socket")
		testing.expect(t, sock_a != {}, "Socket in inst_a")
		// Add UNSAVED child `Hat` under nested_owned `Socket` and UNSAVED component `Light` on `inst_a`
		hat_a := engine.transform_new("Hat", sock_a)
		_, lt_a := engine.transform_get_or_add_comp(inst_a, engine.Light)
		if lt_a != nil do lt_a.intensity = 6.5

		// Duplicate `inst_a` -> `inst_b` BEFORE saving!
		inst_b := engine.scene_duplicate_subtree(inst_a)
		testing.expect(t, inst_b != {}, "scene_duplicate_subtree must succeed")
		hat_b := find_desc_31(&tc.world, inst_b, "Hat")
		testing.expect(t, hat_b != {}, "duplicated instance B must preserve unsaved Added_Object `Hat`")
		if hat_a != {} && hat_b != {} {
			ta := engine.pool_get(&tc.world.transforms, engine.Handle(hat_a))
			tb := engine.pool_get(&tc.world.transforms, engine.Handle(hat_b))
			testing.expectf(t, ta != nil && tb != nil && ta.local_id != tb.local_id,
				"duplicated Added_Object LIDs must be distinct (A=%d, B=%d)",
				ta != nil ? ta.local_id : 0, tb != nil ? tb.local_id : 0)
		}
		_, lt_b := engine.transform_get_comp(inst_b, engine.Light)
		testing.expectf(t, lt_b != nil && abs(lt_b.intensity - 6.5) < 1e-4 && lt_a != nil && lt_b.local_id != lt_a.local_id,
			"duplicated Added_Component must preserve value 6.5 with distinct LID")

		// Save Host.scene, then DELETE Base.scene and re-save Host.scene -> structural overrides must NOT be wiped!
		testing.expect(t, engine.scene_save(sc_h, p_host), "save Host.scene with Base intact")
		_ = os.remove(p_base)
		asset_pipeline.asset_db_refresh()
		testing.expect(t, engine.scene_save(sc_h, p_host), "re-save Host.scene while Base.scene is missing")
		testing.expectf(t, len(sc_h.nested_scenes) >= 2 &&
			len(sc_h.nested_scenes[0].added_objects) >= 1 &&
			len(sc_h.nested_scenes[0].added_components) >= 1,
			"saving while source prefab is missing must preserve added_objects (%d) and added_components (%d)",
			len(sc_h.nested_scenes) > 0 ? len(sc_h.nested_scenes[0].added_objects) : 0,
			len(sc_h.nested_scenes) > 0 ? len(sc_h.nested_scenes[0].added_components) : 0)
	}

	// 4. D4 P1-1: unfocused single-window VSync frame with `!swapchain_waited` must apply background throttle!
	{
		testing.expect(t,
			wnd.should_apply_background_throttle(swapped = true, has_secondary_vp = false, main_mailbox_active = false, swapchain_waited = false),
			"Unfocused single-window VSync frame where acquire did not wait must apply background throttle")
		testing.expect(t,
			!wnd.should_apply_background_throttle(swapped = true, has_secondary_vp = false, main_mailbox_active = false, swapchain_waited = true),
			"Swapchain-waited VSync frame must not double-throttle")
	}
}

@(private = "file")
_iter32_cleanup_hook_hits: int

@(private = "file")
_iter32_cleanup_hook_cb :: proc() {
	_iter32_cleanup_hook_hits += 1
}

@(test)
test_v01_iter32_critical_fixes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. D4 P0-1: `wnd.run_guarded_surface` must invoke `on_surface_fault_cleanup_hook` on fault
	//    and `gfx.pass_abort_if_active()` must safely no-op outside an active pass.
	{
		gfx.pass_abort_if_active()
		prev_hook := wnd.on_surface_fault_cleanup_hook
		_iter32_cleanup_hook_hits = 0
		wnd.on_surface_fault_cleanup_hook = _iter32_cleanup_hook_cb
		defer wnd.on_surface_fault_cleanup_hook = prev_hook

		defer _ = wnd.retry_all_faulted_surfaces()
		ran := wnd.run_guarded_surface("iter32_test_surface", "Iter32", proc() {
			_ = crash_journal.sandbox_trigger_custom_fault(1, "iter32_synthetic_ui_fault", "iter32.odin", "iter32_surface", 1)
		}, false)
		testing.expect(t, !ran, "run_guarded_surface must return false when surface faults")
		testing.expect_value(t, _iter32_cleanup_hook_hits, 1)
	}

	// 2. D3 P0-1 & P0-2: `plan_extract_procedure` and `bit_set` switch-case population must
	//    escape literal braces properly (no `%!(MISSING CLOSE BRACE)` corruption!).
	{
		src_ext := `package iter32_actions
Flag :: enum u8 { A, B }
Flags :: bit_set[Flag]
demo :: proc(f: Flags) -> int {
	x := 1
	x += 2
	switch f {
	}
	return x
}
`
		doc: intel.Document
		testing.expect(t, intel.document_init(&doc, "iter32_actions.odin", context.allocator), "doc init")
		defer intel.document_destroy(&doc, context.allocator)
		_ = intel.document_update(&doc, src_ext, 1)

		sel_s := strings.index(src_ext, "x += 2")
		sel_e := sel_s + len("x += 2")
		ext_act, ok_ext := intel.plan_extract_procedure(&doc, nil, nil, sel_s, sel_e, "bump_x", context.temp_allocator)
		testing.expect(t, ok_ext && len(ext_act.edits) >= 2, "plan_extract_procedure must succeed")
		if ok_ext && len(ext_act.edits) >= 2 {
			body := ext_act.edits[0].new_text
			testing.expectf(t, strings.contains(body, "{\n") && strings.contains(body, "\n}") && !strings.contains(body, "MISSING CLOSE BRACE"),
				"extracted proc must contain valid braces without fmt error, got:\n%s", body)
		}

		sw_off := strings.index(src_ext, "switch f")
		acts := intel.get_code_actions(&doc, nil, nil, sw_off, -1, -1, context.temp_allocator)
		found_sw := false
		for a in acts {
			if a.kind == .Populate_Switch_Cases && len(a.edits) > 0 {
				found_sw = true
				txt := a.edits[0].new_text
				testing.expectf(t, strings.contains(txt, "case {.A}:") && strings.contains(txt, "case {.B}:") && !strings.contains(txt, "MISSING CLOSE BRACE"),
					"bit_set switch population must emit valid `{.A}`/`{.B}` cases, got:\n%s", txt)
			}
		}
		testing.expect(t, found_sw, "Populate_Switch_Cases action must be produced for bit_set switch")
	}

	// 3. D3 P0-3, P1-1, P1-2, P1-3: host-added component edit does not record prefab override,
	//    duplicated prefab instances get distinct `local_id_in_parent`, Undo of prefab-owned
	//    component restores `sc.local_ids`, and Undo/Redo of removing host-added component
	//    round-trips `Added_Component` without emitting bogus `Removed_Component`.
	{
		root32 :: "haati/tests/fixtures/_iter32_prefab_tmp"
		_ = os.make_directory_all(root32)
		defer {
			_remove_tree(root32)
			engine.asset_db_shutdown()
		}
		engine.asset_db_init(root32)

		tc := test_ctx_begin("")
		prev_up := context.user_ptr
		context.user_ptr = &tc.uc
		defer {
			context.user_ptr = prev_up
			test_ctx_end(tc)
		}

		us: undo.Undo_Stack
		undo.init(&us); defer undo.destroy(&us)
		prev_u := undo.get(); undo.install(&us); defer undo.install(prev_u)

		p_base := root32 + "/Base.scene"
		{
			sc_b := engine.scene_new()
			engine.sm_scene_set_active(sc_b)
			engine.scene_ensure_root(sc_b)
			tc.scene = sc_b
			lamp_h := engine.transform_new("Lamp", engine.Transform_Handle(sc_b.root.handle))
			_, lt := engine.transform_get_or_add_comp(lamp_h, engine.Light)
			if lt != nil do lt.intensity = 2.0
			testing.expect(t, engine.scene_save(sc_b, p_base), "save Base.scene")
		}
		asset_pipeline.asset_db_refresh()
		g_base_raw, ok_gb := engine.asset_db_get_guid(p_base)
		testing.expect(t, ok_gb, "guid Base.scene")
		g_base := engine.Asset_GUID(g_base_raw)

		find_desc_32 :: proc(w: ^engine.World, root: engine.Transform_Handle, name: string) -> engine.Transform_Handle {
			if root == {} || !engine.pool_valid(&w.transforms, engine.Handle(root)) do return {}
			tr := engine.pool_get(&w.transforms, engine.Handle(root))
			if tr == nil do return {}
			if tr.name == name do return root
			for ch in tr.children {
				if hit := find_desc_32(w, engine.Transform_Handle(ch.handle), name); hit != {} do return hit
			}
			return {}
		}

		sc_h := engine.scene_new()
		engine.sm_scene_set_active(sc_h)
		engine.scene_ensure_root(sc_h)
		tc.scene = sc_h
		inst_a := engine.scene_instantiate_guid_nested(g_base, engine.Transform_Handle(sc_h.root.handle))
		lamp_a := find_desc_32(&tc.world, inst_a, "Lamp")
		testing.expect(t, lamp_a != {}, "Lamp in inst_a")

		// D3 P1-1: duplicated sibling prefab instance must receive a distinct `local_id_in_parent`.
		inst_b := engine.scene_duplicate_subtree(inst_a)
		testing.expect(t, inst_b != {}, "duplicate inst_a -> inst_b")
		ns_a := engine.scene_find_nested_scene_for_host(sc_h, inst_a)
		ns_b := engine.scene_find_nested_scene_for_host(sc_h, inst_b)
		testing.expect(t, ns_a != nil && ns_b != nil, "both instances must have NestedScene records")
		if ns_a != nil && ns_b != nil {
			testing.expectf(t, ns_a.local_id_in_parent != ns_b.local_id_in_parent && ns_b.local_id_in_parent == ns_b.local_id,
				"duplicated sibling NestedScene must have distinct local_id_in_parent (A=%d, B=%d, B.lid=%d)",
				ns_a.local_id_in_parent, ns_b.local_id_in_parent, ns_b.local_id)
		}

		// D3 P0-3: editing a host-added component (`!nested_owned`) on a nested_owned child must NOT
		// create a bogus prefab `Override` on `ns_a`.
		cam_owned, cam_raw := engine.transform_add_comp(lamp_a, .Camera)
		testing.expect(t, cam_raw != nil, "attach host Camera on Lamp")
		cam := cast(^engine.Camera)cam_raw
		testing.expect(t, !cam.nested_owned, "host-added Camera must have nested_owned == false")
		cam_lid := cam.local_id
		cam_guid := uuid.to_string(engine.get_guid_by_type_key(.Camera), context.temp_allocator)
		cam_tid := engine.get_typeid_by_type_key(.Camera)
		lamp_tr := engine.pool_get(&tc.world.transforms, engine.Handle(lamp_a))
		_, ok_rec_add := engine.nested_scene_record_component_added(sc_h, inst_a, lamp_tr.local_id, cam_lid, cam_guid, cam_raw, cam_tid)
		testing.expect(t, ok_rec_add, "record host-added Camera on ns_a")
		testing.expect_value(t, len(ns_a.added_components), 1)

		sess := undo.edit_session_begin({undo.edit_target_pooled(cam_owned.handle, &cam.fov, typeid_of(f32))}, "Edit Host Cam FOV")
		cam.fov = 95.0
		undo.edit_session_end(&sess)
		testing.expect_value(t, len(ns_a.overrides), 0)

		// D3 P1-3: removing host-added component via `.Comp_Added_Removed` must round-trip Undo/Redo
		// without adding any `Removed_Component` entry!
		cam_tlv, ok_cam_tlv := engine.tlv_encode_any(cam_raw, cam_tid, context.temp_allocator, engine.EXT_TYPE_KEY, cam_guid)
		testing.expect(t, ok_cam_tlv, "encode host Camera TLV")
		g_rm := undo.group_begin("Remove Host Camera")
		undo.record_remove_component(lamp_a, cam_owned.handle)
		was_unrec := engine.nested_scene_unrecord_component_added(sc_h, inst_a, cam_lid)
		testing.expect(t, was_unrec, "nested_scene_unrecord_component_added must retract Added_Component")
		undo.record_added_component_removed_on_instance(sc_h, inst_a, lamp_tr.local_id, cam_lid, cam_guid, cam_tlv)
		undo.group_commit(&g_rm)
		undo.group_end(&g_rm)
		testing.expect_value(t, len(ns_a.added_components), 0)
		testing.expect_value(t, len(ns_a.removed_components), 0)

		undo.apply_undo(&us)
		_, cam_after_undo := engine.transform_get_comp(lamp_a, engine.Camera)
		testing.expect(t, cam_after_undo != nil, "Undo must restore host-added Camera")
		testing.expect_value(t, len(ns_a.added_components), 1)
		testing.expect_value(t, len(ns_a.removed_components), 0)

		undo.apply_redo(&us)
		_, cam_after_redo := engine.transform_get_comp(lamp_a, engine.Camera)
		testing.expect(t, cam_after_redo == nil, "Redo must remove host-added Camera again")
		testing.expect_value(t, len(ns_a.added_components), 0)
		testing.expect_value(t, len(ns_a.removed_components), 0)

		// D3 P1-2: removing a prefab-owned component (`nested_owned == true`, composed `INSTANCE_LID_BIT`)
		// and undoing must re-register the restored live handle in `sc_h.local_ids`!
		lt_h, lt_ptr := engine.transform_get_comp(lamp_a, engine.Light)
		testing.expect(t, lt_ptr != nil && lt_ptr.nested_owned, "Lamp must carry prefab-owned Light")
		lt_lid := lt_ptr.local_id
		testing.expect(t, (lt_lid & engine.INSTANCE_LID_BIT) != 0, "prefab-owned Light lid must carry INSTANCE_LID_BIT")
		undo.record_remove_component(lamp_a, lt_h.handle)
		undo.apply_undo(&us)
		lt_rest_h, lt_rest_ptr := engine.transform_get_comp(lamp_a, engine.Light)
		testing.expect(t, lt_rest_ptr != nil && lt_rest_ptr.nested_owned, "Undo must restore prefab-owned Light")
		mapped_h, mapped_ok := engine.bimap_get(&sc_h.local_ids, lt_lid)
		testing.expectf(t, mapped_ok && mapped_h == lt_rest_h.handle && engine.world_pool_valid(&tc.world, mapped_h),
			"sc_h.local_ids must map composed prefab lid to restored live Light handle (ok=%v match=%v)", mapped_ok, mapped_h == lt_rest_h.handle)
	}

	// 4. D2 P0-1, P1-1, P1-2, P1-3: struct `[3]u8` / `bit_field` / container override safety,
	//    `Event_Rig_Eval` `Bounded_Array` `.count`, split-pin `By_Reference` transpilation,
	//    `bit_field` split non-addressable, and fixed-array broadcast lossless lifting!
	{
		// 4a. D2 P0-1: `[3]u8`, container field, and packed `bit_field u8` override + readback without OOB.
		g_s: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_s)
		cfg_sd := engine.VG_Struct_Decl{name = strings.clone("Safe_Cfg")}
		append(&cfg_sd.fields, engine.VG_Struct_Field{name = strings.clone("tint"), pin_type = .Vec3, custom_type = strings.clone("[3]u8")})
		append(&cfg_sd.fields, engine.VG_Struct_Field{name = strings.clone("sentinel"), pin_type = .U32})
		append(&cfg_sd.fields, engine.VG_Struct_Field{name = strings.clone("items"), pin_type = .Float, container_kind = .Dynamic_Array})
		append(&g_s.structs, cfg_sd)

		bf_d := engine.VG_Bit_Field_Decl{name = strings.clone("Tiny_Bits"), backing_type = strings.clone("u8")}
		append(&bf_d.fields, engine.VG_Bit_Field_Member{name = strings.clone("signed_a"), type_name = strings.clone("i32"), bit_width = 3})
		append(&bf_d.fields, engine.VG_Bit_Field_Member{name = strings.clone("unsigned_b"), type_name = strings.clone("u32"), bit_width = 5})
		append(&g_s.bit_fields, bf_d)

		append(&g_s.variables, engine.VG_Var_Decl{name = strings.clone("cfg"), pin_type = .Struct_Val, custom_type_name = strings.clone("Safe_Cfg")})
		append(&g_s.variables, engine.VG_Var_Decl{name = strings.clone("bits"), pin_type = .Struct_Val, custom_type_name = strings.clone("Tiny_Bits")})

		bb: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb)
		engine.vg_sync_blackboard(&g_s, &bb)
		engine.vg_apply_instance_overrides(&g_s, &bb,
			"cfg.sentinel=305419896;cfg.tint=1.0,0.5,0.0;cfg.items=42.0;bits.signed_a=-2;bits.unsigned_b=19")

		cfg_fl, cfg_sz, _ := engine.vg_struct_layout(&g_s, "Safe_Cfg", context.temp_allocator)
		cfg_blob := bb.var_blobs["cfg"]
		testing.expect(t, len(cfg_blob) >= cfg_sz && len(cfg_fl) == 3, "Safe_Cfg layout + blob present")
		if len(cfg_blob) >= cfg_sz && len(cfg_fl) == 3 {
			s_tint, _ := engine.vg_read_struct_field_slot(cfg_blob[:cfg_sz], cfg_fl[0])
			s_sent, _ := engine.vg_read_struct_field_slot(cfg_blob[:cfg_sz], cfg_fl[1])
			testing.expectf(t, abs(s_tint.val_vec3.x - 1.0) < 0.01 && abs(s_tint.val_vec3.y - 0.5) < 0.01 && abs(s_tint.val_vec3.z) < 0.01,
				"[3]u8 tint must round-trip cleanly (got %v)", s_tint.val_vec3)
			testing.expect_value(t, s_sent.val_u32, u32(305419896))
			// Container field `items` must remain all-zero (never clobbered by bogus scalar override).
			items_all_zero := true
			for b in cfg_blob[cfg_fl[2].offset : cfg_fl[2].offset + cfg_fl[2].size] {
				if b != 0 do items_all_zero = false
			}
			testing.expect(t, items_all_zero, "container field inside struct must ignore scalar overrides")
		}

		bf_fl, bf_sz, _ := engine.vg_struct_layout(&g_s, "Tiny_Bits", context.temp_allocator)
		bf_blob := bb.var_blobs["bits"]
		testing.expectf(t, bf_sz == 1 && len(bf_blob) >= 1 && len(bf_fl) == 2, "Tiny_Bits must be 1 byte (sz=%d)", bf_sz)
		if len(bf_blob) >= 1 && len(bf_fl) == 2 {
			s_a, _ := engine.vg_read_struct_field_slot(bf_blob[:bf_sz], bf_fl[0])
			s_b, _ := engine.vg_read_struct_field_slot(bf_blob[:bf_sz], bf_fl[1])
			testing.expect_value(t, s_a.val_int, i32(-2))
			testing.expect_value(t, s_b.val_u32, u32(19))
		}

		// 4b. D2 P1-2: splitting a `bit_field` pin marks members non-addressable, and wiring a
		//     normal struct split output to a `By_Reference` input emits `&((...).field)` (not `&st.var`).
		gv_bf := engine.vg_add_node(&g_s, .Get_Variable, {}, "bits")
		testing.expect(t, engine.vg_split_pin_inline(&g_s, gv_bf, true, 1), "split Tiny_Bits Ref pin")
		if bfn := engine.vg_find_node(&g_s, gv_bf); bfn != nil {
			for p in bfn.outputs {
				if p.split_parent_name != "" {
					testing.expect(t, !p.is_addressable, "bit_field split member must NOT be marked is_addressable")
				}
			}
		}

		g_ref: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_ref)
		g_ref.name = strings.clone("iter32_split_ref")
		st_sd := engine.VG_Struct_Decl{name = strings.clone("Stats")}
		append(&st_sd.fields, engine.VG_Struct_Field{name = strings.clone("hp"), pin_type = .Float})
		append(&g_ref.structs, st_sd)
		append(&g_ref.variables, engine.VG_Var_Decl{name = strings.clone("stats"), pin_type = .Struct_Val, custom_type_name = strings.clone("Stats")})
		ev_uid := engine.vg_add_node(&g_ref, .Event_Init, {})
		gv_st  := engine.vg_add_node(&g_ref, .Get_Variable, {}, "stats")
		testing.expect(t, engine.vg_split_pin_inline(&g_ref, gv_st, true, 1), "split Stats Ref pin")
		hp_out_idx := -1
		if sn := engine.vg_find_node(&g_ref, gv_st); sn != nil {
			for op, oi in sn.outputs {
				if op.split_field_name == "hp" { hp_out_idx = oi; break }
			}
		}
		testing.expect(t, hp_out_idx >= 0, "split hp output pin exists")
		call_uid := engine.vg_add_node(&g_ref, .Odin_Function_Node, {}, "heal_ptr")
		if cn := engine.vg_find_node(&g_ref, call_uid); cn != nil {
			delete(cn.hot_proc_target)
			delete(cn.odin_body)
			cn.hot_proc_target = strings.clone("heal_ptr")
			cn.odin_body       = strings.clone("hp_ptr^ += 1.0")
			for ip in cn.inputs {
				delete(ip.name); delete(ip.default_str); delete(ip.custom_type_name)
				delete(ip.split_parent_name); delete(ip.split_field_name); delete(ip.enum_variants); delete(ip.bound_expr)
			}
			clear(&cn.inputs)
			for op in cn.outputs {
				delete(op.name); delete(op.default_str); delete(op.custom_type_name)
				delete(op.split_parent_name); delete(op.split_field_name); delete(op.enum_variants); delete(op.bound_expr)
			}
			clear(&cn.outputs)
			append(&cn.inputs,  engine.VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
			append(&cn.inputs,  engine.VG_Pin_Def{name = strings.clone("hp_ptr"), pin_type = .Float, pass_mode = .By_Reference})
			append(&cn.outputs, engine.VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		}
		append(&g_ref.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 0, to_uid = call_uid, to_pin = 0})
		append(&g_ref.wires, engine.VG_Wire{from_uid = gv_st, from_pin = hp_out_idx, to_uid = call_uid, to_pin = 1})
		em_ref, _ := vs.transpile_graph_to_odin(&g_ref, context.temp_allocator)
		testing.expectf(t, strings.contains(em_ref, "&((&st.stats).hp)") && !strings.contains(em_ref, "heal_ptr(&st.stats)"),
			"split struct output wired to ^Ref input must take field address (not &st.stats), got:\n%s", em_ref)

		// 4c. D2 P1-1: `Event_Rig_Eval` with `Bounded_Array` defaults must emit `.count = 2` (not `.len = 2`).
		g_rig: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_rig)
		g_rig.name = strings.clone("iter32_rig_bounded")
		b_var := engine.VG_Var_Decl{
			name           = strings.clone("weights"),
			pin_type       = .Float,
			is_array       = true,
			container_kind = .Bounded_Array,
			array_count    = 0,
		}
		append(&b_var.default_f32_list, 0.25, 0.75)
		append(&g_rig.variables, b_var)
		rig_ev := engine.vg_add_node(&g_rig, .Event_Rig_Eval, {})
		rig_st := engine.vg_add_node(&g_rig, .Odin_Function_Node, {}, "Touch")
		if rn := engine.vg_find_node(&g_rig, rig_st); rn != nil {
			delete(rn.odin_body)
			rn.odin_body = strings.clone("_ = st.weights.count")
		}
		append(&g_rig.wires, engine.VG_Wire{from_uid = rig_ev, from_pin = 0, to_uid = rig_st, to_pin = 0})
		em_rig, _ := vs.transpile_graph_to_odin(&g_rig, context.temp_allocator)
		testing.expectf(t, strings.contains(em_rig, "st.weights.count = 2") && !strings.contains(em_rig, "st.weights.len"),
			"Event_Rig_Eval Bounded_Array init must emit `.count = 2` (never `.len`), got:\n%s", em_rig)

		// 4d. D2 P1-3: fixed-array scalar broadcasts (`st.arr = 5.0`, `st.arr += 1.0`) must stay lossless
		//     inline Odin, and unwired `Set_Variable` on `[4]f32` must emit `[4]f32{}` (never `[8]f32{}`).
		src_arr := `package iter32_arr_bcast

Arr_State :: struct {
	arr: [4]f32,
}

@(event = "init")
on_init :: proc(st: ^Arr_State) {
	st.arr = 5.0
	st.arr += 1.0
}
`
		g_arr: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_arr)
		d_arr, ok_arr := engine.vg_lift_odin_source_to_graph(&g_arr, src_arr, "iter32_arr_bcast", context.temp_allocator)
		testing.expectf(t, ok_arr && len(d_arr) == 0, "fixed-array broadcast script must lift cleanly (ok=%v diags=%d)", ok_arr, len(d_arr))
		em_arr, _ := vs.transpile_graph_to_odin(&g_arr, context.temp_allocator)
		testing.expectf(t, strings.contains(em_arr, "st.arr = 5.0") && strings.contains(em_arr, "st.arr += 1.0"),
			"fixed-array scalar broadcasts must stay lossless inline Odin, got:\n%s", em_arr)

		g_sv: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_sv)
		g_sv.name = strings.clone("iter32_set_arr4")
		append(&g_sv.variables, engine.VG_Var_Decl{
			name           = strings.clone("arr4"),
			pin_type       = .Float,
			is_array       = true,
			container_kind = .Fixed_Array,
			array_count    = 4,
		})
		ev_sv := engine.vg_add_node(&g_sv, .Event_Init, {})
		sv_id := engine.vg_add_node(&g_sv, .Set_Variable, {}, "arr4")
		append(&g_sv.wires, engine.VG_Wire{from_uid = ev_sv, from_pin = 0, to_uid = sv_id, to_pin = 0})
		em_sv, _ := vs.transpile_graph_to_odin(&g_sv, context.temp_allocator)
		testing.expectf(t, strings.contains(em_sv, "st.arr4 = [4]f32{}") && !strings.contains(em_sv, "[8]f32"),
			"unwired Set_Variable on [4]f32 must emit `[4]f32{}` (never `[8]f32{}`), got:\n%s", em_sv)
	}

	// 5. Privacy redaction (WolfGuard crash_journal + Overwatch reports), unlocked core scripts,
	//    `core_components/cad_csg` placement, and `3D Physics Wrapper (Macklin SDF)` manifest labels.
	{
		testing.expect(t, os.exists("core_components/cad_csg/haati.plugin"), "cad_csg must live in core_components/")
		if p3d_m, err := os.read_entire_file("core_components/physics3d/haati.plugin", context.temp_allocator); err == nil {
			testing.expect(t, strings.contains(string(p3d_m), "3D Physics Wrapper (Macklin SDF)"),
				"physics3d manifest must identify itself as 3D Physics Wrapper (Macklin SDF)")
		}
		if sdf_m, err := os.read_entire_file("core_components/physics_sdf/haati.plugin", context.temp_allocator); err == nil {
			testing.expect(t, strings.contains(string(sdf_m), "Macklin SDF Physics"),
				"physics_sdf manifest must identify itself as Macklin SDF Physics")
		}

		// Zero-heap WolfGuard crash path redaction: strips user/PC prefixes, keeps engine-relative path.
		buf: [512]byte
		r_eng := crash_journal.redact_path_contextless(`C:\Users\PrivateUser\Desktop\Haati-main\Haati_Engine\haati\editor\main.odin`, buf[:])
		testing.expectf(t, r_eng == "<engine>/haati/editor/main.odin" && !strings.contains(r_eng, "PrivateUser"),
			"crash_journal must redact engine host prefix (got %q)", r_eng)
		r_ext := crash_journal.redact_path_contextless(`C:\Users\PrivateUser\Documents\secret.txt`, buf[:])
		testing.expectf(t, r_ext == "<external>/secret.txt" && !strings.contains(r_ext, "PrivateUser"),
			"crash_journal must redact external host path to <external>/<basename> (got %q)", r_ext)

		// Overwatch report redaction: strips C:\Users\<name>\... while preserving GPU model name!
		ow_p := ow.redact_report_path(`C:\Users\PrivateUser\Desktop\Haati-main\Haati_Engine\haati\logs\overwatch/perf.csv`,
			`C:\Users\PrivateUser\Desktop\Haati-main\Haati_Engine`, "", context.temp_allocator)
		testing.expectf(t, ow_p == "<engine>/haati/logs/overwatch/perf.csv" && !strings.contains(ow_p, "PrivateUser"),
			"overwatch redact_report_path must strip host prefix (got %q)", ow_p)
		ow_txt := ow.redact_report_text(
			`Primary GPU: AMD Radeon RX 7900 XTX | Fault at C:\Users\PrivateUser\Desktop\foo\bar.odin`,
			`C:\Users\PrivateUser\Desktop\Haati-main\Haati_Engine`, "", context.temp_allocator)
		testing.expectf(t, strings.contains(ow_txt, "AMD Radeon RX 7900 XTX") && !strings.contains(ow_txt, "PrivateUser"),
			"overwatch redact_report_text must keep GPU name and scrub user home path (got %q)", ow_txt)
	}
}

@(test)
test_code_studio_smart_fold_auto_align_and_drag_move :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Highlighted text drag-move & Ctrl-copy via `cc.canvas_move_or_copy_range`
	{
		init_txt := "Foo :: struct {\n\ta: bool,\n\tb: f32,\n\tc: u8,\n}\n"
		c: cc.Canvas
		cc.canvas_init(&c, init_txt, context.allocator)
		defer cc.canvas_destroy(&c)

		line_a_start := strings.index(init_txt, "\ta: bool,\n")
		line_a_end   := line_a_start + len("\ta: bool,\n")
		dst_end      := strings.index(init_txt, "}\n")
		ok_mv := cc.canvas_move_or_copy_range(&c, line_a_start, line_a_end, dst_end, false, 1.0)
		testing.expect(t, ok_mv, "canvas_move_or_copy_range must move a highlighted field line cleanly")
		after_mv := cc.canvas_text(&c)
		testing.expectf(t, strings.index(after_mv, "\tb: f32,\n") < strings.index(after_mv, "\ta: bool,\n"),
			"moved field 'a' must appear after 'b', got:\n%s", after_mv)
	}

	// 2A. Struct Auto-Align resolves `engine.CompData` lazily via `Package_Index` (zero external-type lockout!)
	{
		comp_src := `package physics3d
import "haati:engine"
TestCollider :: struct {
	using base: engine.CompData,
	flag_a:     bool,
	size:       [3]f32,
	flag_b:     bool,
	radius:     f32,
	density:    f32,
}
`
		reps := intel.compute_struct_layouts_from_source(comp_src, cs.get_studio_intel_index(), context.temp_allocator, "core_components/physics3d/component_colliders.odin")
		testing.expect(t, len(reps) == 1, "must detect TestCollider struct report")
		if len(reps) == 1 {
			r := reps[0]
			testing.expect(t, !r.has_unknown_fields, "engine.CompData must resolve lazily through haati:engine -> core.CompData")
			testing.expect(t, !r.has_unknown_movable_fields, "movable fields must all resolve")
			testing.expectf(t, r.optimal_reordered_size > 0 && r.optimal_reordered_size < r.total_size,
				"TestCollider padding must report savings (cur=%d opt=%d)", r.total_size, r.optimal_reordered_size)
			patched, pok := intel.build_pack_struct_fields_edit(comp_src, r, context.temp_allocator)
			testing.expect(t, pok, "build_pack_struct_fields_edit must pack TestCollider")
			testing.expect(t, strings.index(patched, "using base:") < strings.index(patched, "size:"),
				"leading 'using base' must remain pinned at offset 0")
			testing.expect(t, strings.index(patched, "radius:") < strings.index(patched, "flag_a:"),
				"4-byte aligned f32 fields must be sorted before 1-byte bool fields")
		}
	}

	// 2B. Even with a genuinely unresolved leading `using base: missing_pkg.Base`, movable fields still Auto-Align!
	{
		ext_src := `package demo
ExtStruct :: struct {
	using base: missing_pkg.UnknownBase,
	a:          bool,
	big:        u64,
	b:          bool,
	mid:        u32,
}
`
		reps := intel.compute_struct_layouts_from_source(ext_src, nil, context.temp_allocator)
		testing.expect(t, len(reps) == 1, "must report ExtStruct")
		if len(reps) == 1 {
			r := reps[0]
			testing.expect(t, r.has_unknown_fields, "unresolved leading using base marks has_unknown_fields")
			testing.expect(t, !r.has_unknown_movable_fields, "unresolved pinned leading using must NOT block movable sorting")
			testing.expectf(t, r.optimal_reordered_size > 0 && r.optimal_reordered_size < r.total_size,
				"movable fields must report padding savings even with unresolved pinned using (cur=%d opt=%d)", r.total_size, r.optimal_reordered_size)
			patched, pok := intel.build_pack_struct_fields_edit(ext_src, r, context.temp_allocator)
			testing.expect(t, pok, "1-click Auto-Align must succeed when only pinned leading using is external")
			testing.expect(t, strings.index(patched, "using base:") < strings.index(patched, "big:") &&
				strings.index(patched, "big:") < strings.index(patched, "mid:") &&
				strings.index(patched, "mid:") < strings.index(patched, "a:"),
				"Auto-Align must pin leading using and order u64 -> u32 -> bool")
		}
	}

	// 3. `import` blocks + `struct`, `bit_field`, `distinct bit_field`, `enum`, `union`, `proc` folding + Smart Fold!
	{
		fold_src := `package fold_demo

import "core:fmt"
import "core:math"
import "core:strings"

MyStruct :: struct {
	x: f32,
	y: f32,
}

MyBits :: distinct bit_field u8 {
	a: bool | 1,
	b: u8   | 3,
}

MyEnum :: enum u8 {
	One,
	Two,
}

my_proc :: proc(v: int) -> int {
	if v > 0 {
		return v
	}
	return 0
}
`
		lex_regs := cc.detect_odin_fold_regions(fold_src, context.temp_allocator)
		ast_regs := cs.compute_ast_fold_regions(fold_src, context.temp_allocator)
		has_lex_imp, has_ast_imp, has_ast_bf, has_ast_st, has_ast_en, has_ast_pr := false, false, false, false, false, false
		for r in lex_regs {
			if r.start_line == 3 && r.end_line == 5 do has_lex_imp = true
		}
		for r in ast_regs {
			switch r.kind {
			case "import":    if r.start_line == 3 && r.end_line == 5 do has_ast_imp = true
			case "struct":    has_ast_st = true
			case "bit_field": has_ast_bf = true
			case "enum":      has_ast_en = true
			case "proc":      has_ast_pr = true
			}
		}
		testing.expect(t, has_lex_imp, "lexical fold detector must fold consecutive import lines (3..5)")
		testing.expect(t, has_ast_imp, "AST fold detector must fold consecutive import lines (3..5)")
		testing.expect(t, has_ast_st && has_ast_bf && has_ast_en && has_ast_pr,
			"AST fold detector must cover struct, distinct bit_field, enum, and proc")

		// Verify Smart Fold (Collapse All -> click struct expands -> leave auto-collapses -> arrow pin stays open!)
		fm: cc.Fold_Map
		cc.fold_map_init(&fm, context.allocator)
		defer cc.fold_map_destroy(&fm)

		total_lines := strings.count(fold_src, "\n") + 1
		cc.fold_map_set_regions(&fm, lex_regs, total_lines)
		testing.expect(t, cc.fold_map_collapse_all_smart(&fm, total_lines), "collapse_all_smart must collapse top-level regions")
		testing.expect(t, fm.smart_auto_collapse, "collapse_all_smart must enable smart_auto_collapse")

		imp_idx  := fm.fold_by_start[3]
		st_idx   := fm.fold_by_start[7]
		bf_idx   := fm.fold_by_start[12]
		proc_idx := fm.fold_by_start[22]
		testing.expect(t, fm.regions[imp_idx].collapsed && fm.regions[st_idx].collapsed && fm.regions[bf_idx].collapsed && fm.regions[proc_idx].collapsed,
			"all top-level blocks (import, struct, bit_field, proc) must start collapsed")

		// Click MyStruct header (line 7) -> MyStruct expands, others remain collapsed
		testing.expect(t, cc.fold_map_sync_smart_focus(&fm, 7, total_lines), "focusing MyStruct must expand it")
		testing.expect(t, !fm.regions[st_idx].collapsed && fm.regions[bf_idx].collapsed && fm.regions[proc_idx].collapsed,
			"only MyStruct must be expanded while focused")

		// Move cursor to my_proc (line 22) -> MyStruct auto-collapses, my_proc expands (including inner `if`!)
		testing.expect(t, cc.fold_map_sync_smart_focus(&fm, 22, total_lines), "moving to my_proc must swap expanded block")
		testing.expect(t, fm.regions[st_idx].collapsed && !fm.regions[proc_idx].collapsed,
			"leaving unpinned MyStruct must auto-collapse it while expanding my_proc")

		// Click gutter arrow on MyStruct (`fold_map_toggle_pin`) -> expands AND pins open!
		testing.expect(t, cc.fold_map_toggle_pin(&fm, 7, total_lines), "gutter arrow click must expand & pin MyStruct")
		testing.expect(t, !fm.regions[st_idx].collapsed && fm.regions[st_idx].pinned_open,
			"arrow-expanded MyStruct must have pinned_open=true")

		// Move cursor to MyBits (line 12) -> my_proc auto-collapses, MyBits expands, pinned MyStruct STAYS OPEN!
		_ = cc.fold_map_sync_smart_focus(&fm, 12, total_lines)
		testing.expect(t, !fm.regions[st_idx].collapsed && !fm.regions[bf_idx].collapsed && fm.regions[proc_idx].collapsed,
			"pinned MyStruct must stay open while moving to MyBits auto-collapses unpinned my_proc")

		// Click gutter arrow on MyStruct again -> collapses & unpins
		_ = cc.fold_map_toggle_pin(&fm, 7, total_lines)
		testing.expect(t, fm.regions[st_idx].collapsed && !fm.regions[st_idx].pinned_open,
			"second arrow click must collapse & unpin MyStruct")

		// Expand All -> expands everything & disables Smart Fold
		_ = cc.fold_map_set_all_collapsed(&fm, false, total_lines)
		testing.expect(t, !fm.smart_auto_collapse && !fm.regions[imp_idx].collapsed && !fm.regions[st_idx].collapsed,
			"Expand All must open all blocks and disable smart_auto_collapse")
	}
}

@(test)
test_codelens_package_refs_and_tab_session_restore :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Package-wide CodeLens badge counts sibling callers (e.g., `_draw_drum_focus_controls` in `studio_window.odin` + `studio_inline_bars.odin`)
	ib_path := "haati/editor/code_studio/studio_inline_bars.odin"
	if raw, rerr := os.read_entire_file(ib_path, context.temp_allocator); rerr == nil {
		src := string(raw)
		badges := cs.compute_eol_codelens_badges(src, context.temp_allocator, ib_path)
		found_drum := false
		for _, b in badges {
			if b.proc_name == "_draw_drum_focus_controls" {
				found_drum = true
				testing.expectf(t, strings.has_prefix(b.badge_txt, "2 ref(s)"),
					"_draw_drum_focus_controls must count callers across sibling package files (got %q)", b.badge_txt)
				break
			}
		}
		testing.expect(t, found_drum, "CodeLens must detect _draw_drum_focus_controls in studio_inline_bars.odin")
	}

	// 2. Open tab session snapshot & restore + cross-file reference search in engine/core package
	defer cs.shutdown_studio()
	testing.expect(t, cs.open_file_in_studio(ib_path, 743), "open_file_in_studio must open studio_inline_bars.odin")
	cs.refs_search_request("_draw_drum_focus_controls", nil, open_tray = true, anchor_line = 743)
	testing.expect(t, cs.refs_search_wait_idle(3000), "refs_search_request must finish cleanly")
	_, _, _, hits := cs.refs_search_snapshot(context.temp_allocator)
	saw_inline, saw_window := false, false
	for h in hits {
		base := filepath.base(h.file_path)
		if base == "studio_inline_bars.odin" do saw_inline = true
		if base == "studio_window.odin"      do saw_window = true
	}
	testing.expectf(t, saw_inline && saw_window,
		"refs_search_request must find callers in both studio_inline_bars.odin and studio_window.odin (hits=%d inline=%v win=%v)",
		len(hits), saw_inline, saw_window)

	snap_tabs, snap_act := cs.snapshot_open_tabs(context.temp_allocator)
	testing.expect(t, len(snap_tabs) >= 1 && strings.has_suffix(snap_act, "studio_inline_bars.odin"),
		"snapshot_open_tabs must capture open core script path")
	cs.shutdown_studio()
	cs.restore_open_tabs(snap_tabs, snap_act)
	snap_after, act_after := cs.snapshot_open_tabs(context.temp_allocator)
	testing.expect(t, len(snap_after) == len(snap_tabs) && strings.has_suffix(act_after, "studio_inline_bars.odin"),
		"restore_open_tabs must reopen saved script tabs after restart")
}
