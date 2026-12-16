package adversarial_tests

// =============================================================================
// Adversarial & Spike-Hunter Test Suite (`--adversarial`)
// =============================================================================
// Deliberately attacks the engine with hostile, boundary, race, and scale
// workloads designed to expose bugs, stalls, corruptions, and panics rather than
// verifying happy paths:
//   1. 2,000-entity real hierarchy + hot-proc + physics/CSG workload with zero
//      fake sleeps, strict p99/max frame-time gates, and 0-transient-alloc gate
//   2. Transform hierarchy cycle poisoning & NaN/Inf/overflow scale/quat torture
//   3. Hostile `.pak` traversal/truncation/corruption, malformed `HTSCN001` scene
//      binary headers/lengths, and pathological Odin/Visual Script AST inputs
//   4. Async I/O coalescing burst, zero leftover temp files, and restart safety
//   5. Concurrent background `scene_snapshot_owned_file` encode jobs racing
//      against aggressive main-thread scene mutation & `temp_allocator` poison
//   6. Stuck odd-seqlock Wolf Guard SHM recovery, symlink/VFS/path chaos
//   7. Multi-page `core.Pool` ABA generation torture & pointer address stability
//   8. 540-hull World SDF + sparse u64 brickmap CPU no-hitch latency gate
//   9. Randomized 200-step undo/redo/hierarchy/component churn under Tracking_Allocator

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:encoding/uuid"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import cs "haati:editor/code_studio"
import undo "haati:editor/undo"
import vs "haati:editor/visual_script"
import engine "haati:engine"
import catalog "haati:engine/catalog"
import core "haati:engine/core"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import ow "haati:engine/overwatch_ipc"
import cad_csg "haati:packages/cad_csg"
import physics3d "haati:packages/physics3d"
import common "haati:tests/common"

@(private = "package")
_Adv_Alloc_Gate :: struct {
	backing:     runtime.Allocator,
	enabled:     bool,
	alloc_calls: int,
	alloc_bytes: int,
}

@(private = "package")
_adv_alloc_gate_proc :: proc(
	allocator_data: rawptr,
	mode:           runtime.Allocator_Mode,
	size, alignment: int,
	old_memory:     rawptr,
	old_size:       int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	g := (^_Adv_Alloc_Gate)(allocator_data)
	if g.enabled {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			g.alloc_calls += 1
			if size > 0 do g.alloc_bytes += size
		}
	}
	return g.backing.procedure(g.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
_adv_vec3_finite :: proc(v: [3]f32) -> bool {
	return !math.is_nan(v.x) && !math.is_inf(v.x) &&
	       !math.is_nan(v.y) && !math.is_inf(v.y) &&
	       !math.is_nan(v.z) && !math.is_inf(v.z)
}

@(private = "file")
_adv_quat_finite :: proc(q: [4]f32) -> bool {
	return !math.is_nan(q.x) && !math.is_inf(q.x) &&
	       !math.is_nan(q.y) && !math.is_inf(q.y) &&
	       !math.is_nan(q.z) && !math.is_inf(q.z) &&
	       !math.is_nan(q.w) && !math.is_inf(q.w)
}

@(private = "file")
_Adv_Hot_State :: struct {
	ticks: i32,
	phase: f32,
}

@(private = "file")
_adv_hot_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_ = _frame
	context = hot.make_script_context(api)
	st, _ := hot.state_v2_api(api, self, _Adv_Hot_State, "AdvHotState")
	if st == nil do return
	st.ticks += 1
	st.phase += dt
	p := hot.get_pos(api, self)
	p.x += dt * 1.5
	hot.set_pos(api, self, p)
}

// 1. Real 2,000-entity hierarchy + hot-proc + physics/CSG workload with strict
//    per-frame allocation gate, p99/max latency checks, and zero Overwatch spikes.
@(test)
adversarial_2000_entity_real_frame_spike_and_alloc_hunter :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer {
		engine.visual_script_reset_runtime_state()
		engine.hot_cartridge_unload_all()
		engine.hot_cartridge_clear_faults()
		engine.hot_cartridge_clear_status()
		common.teardown(tc)
	}

	root_h := engine.Transform_Handle(tc.scene.root.handle)

	// Build 2,000 transforms across 20-deep chains + sibling branches.
	entities := make([]engine.Transform_Handle, 2000)
	defer delete(entities)
	parent := root_h
	for i in 0 ..< len(entities) {
		p_h := root_h if (i % 20 == 0) else parent
		h := engine.transform_new("AdvEntity", p_h)
		if tr := engine.pool_get(&tc.world.transforms, engine.Handle(h)); tr != nil {
			tr.position = {f32(i % 40) * 0.25, f32((i / 40) % 10) * 0.2, -f32(i % 15)}
		}
		entities[i] = h
		parent = h
	}

	engine.hot_proc_register_static("adv_perf_tick", _adv_hot_tick, "adv_perf.odin")

	shm_req := fmt.tprintf("Local\\Haati_OW_AdvGate_%d", os.get_pid())
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	ow_out_dir_tmp, _ := filepath.join({repo_root, "builds", fmt.tprintf("_ow_adv_%d", os.get_pid())}, context.temp_allocator)
	ow_out_dir := strings.clone(ow_out_dir_tmp, context.allocator)
	defer delete(ow_out_dir, context.allocator)
	_ = os.make_directory_all(ow_out_dir)
	defer _ = os.remove_all(ow_out_dir)

	actual_shm, ext_ok := engine.overwatch_extend_hooks(shm_req, ow_out_dir, 16.6667)
	testing.expect(t, ext_ok && actual_shm != "", "overwatch_extend_hooks must map SHM for adversarial frame test")
	if !ext_ok do return
	defer {
		engine.overwatch_retract_hooks("Adversarial spike hunter finished")
		ow.raw_shm_unlink(actual_shm)
	}

	// Warmup 10 frames so lazy pools/TLS structures settle.
	for _ in 0 ..< 10 {
		engine.overwatch_frame_begin()
		engine.overwatch_phase_begin(.Sim_Tick, "adv_warmup")
		for k in 0 ..< 16 {
			_ = engine.hot_proc_invoke("adv_perf_tick", entities[k * 100], 1.0 / 120.0, nil)
		}
		engine.transform_update_world_parallel(&tc.world)
		engine.overwatch_phase_end(.Sim_Tick)
		engine.overwatch_frame_end(1.0 / 120.0, true)
		free_all(context.temp_allocator)
	}

	spikes_before := engine.overwatch_spike_count()

	gate := _Adv_Alloc_Gate{
		backing = context.allocator,
		enabled = true,
	}
	prev_alloc := context.allocator
	context.allocator = runtime.Allocator{
		procedure = _adv_alloc_gate_proc,
		data      = &gate,
	}

	frame_ms: [180]f64
	for f in 0 ..< len(frame_ms) {
		f_start := time.now()
		engine.overwatch_frame_begin()

		engine.overwatch_phase_begin(.Sim_Tick, "adv_2000_sim")
		for k in 0 ..< 20 {
			idx := (f * 13 + k * 97) % len(entities)
			if tr := engine.pool_get(&tc.world.transforms, engine.Handle(entities[idx])); tr != nil {
				tr.position.y += 0.01
			}
			_ = engine.hot_proc_invoke("adv_perf_tick", entities[idx], 1.0 / 120.0, nil)
		}
		engine.transform_update_world_parallel(&tc.world)
		engine.overwatch_phase_end(.Sim_Tick)

		engine.overwatch_phase_begin(.Swapchain_Present, "adv_present")
		engine.overwatch_phase_end(.Swapchain_Present)

		engine.overwatch_frame_end(1.0 / 120.0, true)
		free_all(context.temp_allocator)
		frame_ms[f] = time.duration_milliseconds(time.since(f_start))
	}

	gate.enabled = false
	context.allocator = prev_alloc

	sorted := frame_ms
	slice.sort(sorted[:])
	p95_ms := sorted[(len(sorted) * 95) / 100]
	p99_ms := sorted[(len(sorted) * 99) / 100]
	max_ms := sorted[len(sorted) - 1]

	testing.expectf(
		t,
		gate.alloc_calls == 0,
		"2000-entity steady loop leaked %d transient heap allocations (%d bytes)",
		gate.alloc_calls, gate.alloc_bytes,
	)
	steady_spikes := engine.overwatch_spike_count() - spikes_before
	testing.expectf(
		t,
		steady_spikes == 0,
		"2000-entity steady loop triggered %d Overwatch spikes (p95=%.2fms p99=%.2fms max=%.2fms)",
		steady_spikes, p95_ms, p99_ms, max_ms,
	)
	testing.expectf(t, p99_ms < 16.67, "p99 frame time %.2f ms exceeded 16.67 ms budget", p99_ms)
	testing.expectf(t, max_ms < 40.0, "max frame time %.2f ms exceeded 40.0 ms ceiling", max_ms)

	// Separate real 128-body physics + CSG collider pileup sanity check.
	vol_h := engine.transform_new("Adv_CSG_Floor", root_h)
	_, vol_ptr := engine.transform_add_comp(vol_h, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)vol_ptr
	testing.expect(t, vol != nil, "CSGVolume must instantiate for adversarial physics pileup")
	if vol != nil {
		cad_csg.reset_CSGVolume(vol)
		cad_csg.csg_volume_add_brush(vol, "Floor", .Add, .Box, {0, -0.5, 0}, {40.0, 1.0, 40.0}, 0, {120, 125, 130, 255}, destructible = false, anchored = true)
		cad_csg.csg_volume_rebuild(vol)
	}

	bodies: [128]engine.Transform_Handle
	for i in 0 ..< len(bodies) {
		bh := engine.transform_new("AdvBody", root_h)
		bx := f32((i % 8) - 4) * 1.1
		by := f32(2.0 + f32(i / 16) * 1.1)
		bz := f32(((i / 8) % 2) * 2 - 1) * 1.2
		engine.transform_set_world_position(bh, {bx, by, bz})
		_, rb_ptr := engine.transform_add_comp(bh, .Rigidbody)
		rb := cast(^physics3d.Rigidbody)rb_ptr
		rb.enabled = true
		rb.use_gravity = true
		if (i % 2) == 0 {
			_, c_ptr := engine.transform_add_comp(bh, .BoxCollider)
			bc := cast(^physics3d.BoxCollider)c_ptr
			bc.enabled = true
			bc.size = {0.5, 0.5, 0.5}
			bc.density = 1.0
		} else {
			_, c_ptr := engine.transform_add_comp(bh, .SphereCollider)
			sc := cast(^physics3d.SphereCollider)c_ptr
			sc.enabled = true
			sc.radius = 0.35
			sc.density = 1.0
		}
		bodies[i] = bh
	}

	for tick in 0 ..< 60 {
		cad_csg.csg_fixed_step(1.0 / 60.0)
		physics3d.physics_step(1.0 / 60.0)
		if tick == 30 {
			_, _ = physics3d.raycast_masked({0, 3.0, 12.0}, {0, 0, -1}, 40.0, physics3d.MASK_WEAPON_TRACE)
		}
		free_all(context.temp_allocator)
	}

	for bh in bodies {
		p := engine.transform_world_position(bh)
		testing.expectf(t, _adv_vec3_finite(p) && p.y > -200.0 && p.y < 200.0, "physics body escaped or became non-finite: %v", p)
		engine.transform_destroy(bh)
	}
}

// 2. Attacks transform hierarchy & math guards with self/multi-node cycles,
//    NaN/+Inf/-Inf inputs, zero quats, and cascading overflow scales.
@(test)
adversarial_transform_nan_inf_overflow_and_cycle_torture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	root_h := engine.Transform_Handle(tc.scene.root.handle)
	a := engine.transform_new("Cycle_A", root_h)
	b := engine.transform_new("Cycle_B", a)
	c := engine.transform_new("Cycle_C", b)
	d := engine.transform_new("Cycle_D", c)

	// Attempt self-parenting and ancestor->descendant cycles (2-node and 4-node).
	engine.transform_set_parent(a, a)
	engine.transform_set_parent(a, b)
	engine.transform_set_parent(a, d)

	if ta := engine.pool_get(&tc.world.transforms, engine.Handle(a)); ta != nil {
		testing.expect_value(t, engine.Transform_Handle(ta.parent.handle), root_h)
	} else {
		testing.expect(t, false, "Cycle_A must remain valid after rejected cycles")
	}
	testing.expect(t, engine.transform_active_in_hierarchy(d), "hierarchy active query must terminate cleanly")

	// Inject NaN, +Inf, -Inf, zero quaternion, and overflow scales/quaternions.
	zero_u := u32(0)
	nan_f := transmute(f32)(zero_u | 0x7FC0_0000)
	pinf_f := transmute(f32)(zero_u | 0x7F80_0000)
	ninf_f := transmute(f32)(zero_u | 0xFF80_0000)

	if ta := engine.pool_get(&tc.world.transforms, engine.Handle(a)); ta != nil {
		ta.position = {nan_f, pinf_f, ninf_f}
		ta.rotation = {0, 0, 0, 0}
		ta.scale = {pinf_f, nan_f, ninf_f}
	}
	if tb := engine.pool_get(&tc.world.transforms, engine.Handle(b)); tb != nil {
		tb.position = {1, 2, 3}
		tb.rotation = {1e25, 1e25, 1e25, 1e25}
		tb.scale = {1e25, 1e25, 1e25}
	}
	if tc_ptr := engine.pool_get(&tc.world.transforms, engine.Handle(c)); tc_ptr != nil {
		tc_ptr.position = {2, 3, 4}
		tc_ptr.rotation = {nan_f, 0, 0, 1}
		tc_ptr.scale = {1e25, 1e25, 1e25}
	}

	engine.transform_update_world_parallel(&tc.world)

	for node in ([?]engine.Transform_Handle{a, b, c, d}) {
		tw := engine.transform_world(node)
		testing.expectf(t, _adv_vec3_finite(tw.position), "poisoned transform position stayed non-finite: %v", tw.position)
		testing.expectf(t, _adv_quat_finite(tw.rotation), "poisoned transform rotation stayed non-finite: %v", tw.rotation)
		testing.expectf(t, _adv_vec3_finite(tw.scale), "poisoned/overflow transform scale became non-finite: %v", tw.scale)
	}
}

@(private = "file")
_build_single_entry_pak :: proc(
	header_template: []u8,
	entry_path:      string,
	payload:         []u8,
	bad_hash:        bool,
	out_path:        string,
) -> bool {
	buf := make([dynamic]u8, 0, 128 + len(entry_path) + len(payload), context.temp_allocator)
	resize(&buf, 24 + len(payload) + 2 + len(entry_path) + 24)
	copy(buf[0:24], header_template[0:24])

	data_off := u64(24)
	if len(payload) > 0 {
		copy(buf[24:24+len(payload)], payload)
	}
	toc_off := data_off + u64(len(payload))
	endian.unchecked_put_u32le(buf[12:16], 1)
	endian.unchecked_put_u64le(buf[16:24], toc_off)

	c := int(toc_off)
	endian.unchecked_put_u16le(buf[c:c+2], u16(len(entry_path)))
	c += 2
	copy(buf[c:c+len(entry_path)], entry_path)
	c += len(entry_path)
	endian.unchecked_put_u64le(buf[c:c+8], data_off)
	endian.unchecked_put_u64le(buf[c+8:c+16], u64(len(payload)))
	h := hash.fnv64a(payload, 0xcbf29ce484222325)
	if bad_hash do h ~= 0xDEAD_BEEF_CAFE_BABE
	endian.unchecked_put_u64le(buf[c+16:c+24], h)

	return os.write_entire_file(out_path, buf[:]) == nil
}

// 3. Crafts hostile .pak archives, corrupted HTSCN001 scene payloads, and
//    pathological Odin/Visual Script inputs.
@(test)
adversarial_hostile_pak_scene_binary_and_ast_payloads :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	sandbox_tmp, _ := filepath.join({repo_root, "builds", fmt.tprintf("_adv_pak_%d", os.get_pid())}, context.temp_allocator)
	sandbox := strings.clone(sandbox_tmp, context.allocator)
	defer delete(sandbox, context.allocator)
	_ = os.remove_all(sandbox)
	src_dir, _ := filepath.join({sandbox, "src"}, context.temp_allocator)
	ext_dir, _ := filepath.join({sandbox, "extract"}, context.temp_allocator)
	_ = os.make_directory_all(src_dir)
	_ = os.make_directory_all(ext_dir)
	defer _ = os.remove_all(sandbox)

	seed_file, _ := filepath.join({src_dir, "ok.txt"}, context.temp_allocator)
	testing.expect_value(t, os.write_entire_file(seed_file, transmute([]u8)string("SEED_DATA")), nil)
	seed_pak, _ := filepath.join({sandbox, "seed.pak"}, context.temp_allocator)
	count, pack_ok := catalog.pak_pack_directory(src_dir, seed_pak)
	testing.expect(t, pack_ok && count == 1, "baseline pak_pack_directory must succeed")
	if !pack_ok do return

	seed_bytes, rerr := os.read_entire_file(seed_pak, context.temp_allocator)
	testing.expect(t, rerr == nil && len(seed_bytes) >= 24, "baseline pak must be readable")
	if rerr != nil || len(seed_bytes) < 24 do return

	// Hostile TOC entry paths must be rejected at pak_open / pak_extract_directory.
	bad_paths := [?]string{
		`foo\..\..\evil.txt`,
		`../escape.txt`,
		`C:/Windows/win.ini`,
		"sub/nul\x00byte.txt",
		"/leading/slash.txt",
		"sub/./dot.txt",
		"sub//empty.txt",
	}
	payload := transmute([]u8)string("HOSTILE")
	for bp, idx in bad_paths {
		pak_p := fmt.tprintf("%s/hostile_%d.pak", sandbox, idx)
		testing.expect(t, _build_single_entry_pak(seed_bytes, bp, payload, false, pak_p), "hostile pak write failed")
		ar, aok := catalog.pak_open(pak_p, context.temp_allocator)
		if aok do catalog.pak_close(&ar)
		testing.expectf(t, !aok, "pak_open accepted hostile path %q", bp)
		testing.expectf(t, !catalog.pak_extract_directory(pak_p, ext_dir, context.temp_allocator), "pak_extract_directory accepted hostile path %q", bp)
	}

	// Bad hash, truncated archive, and absurd entry_count must fail cleanly.
	hash_pak := fmt.tprintf("%s/bad_hash.pak", sandbox)
	testing.expect(t, _build_single_entry_pak(seed_bytes, "clean.txt", payload, true, hash_pak), "bad_hash pak write failed")
	testing.expect(t, !catalog.pak_extract_directory(hash_pak, ext_dir, context.temp_allocator), "corrupted FNV hash must fail extraction")

	trunc_pak := fmt.tprintf("%s/trunc.pak", sandbox)
	_ = os.write_entire_file(trunc_pak, seed_bytes[:12])
	if ar, aok := catalog.pak_open(trunc_pak, context.temp_allocator); aok {
		catalog.pak_close(&ar)
		testing.expect(t, false, "truncated pak header must fail pak_open")
	}

	huge_hdr := make([]u8, len(seed_bytes), context.temp_allocator)
	copy(huge_hdr, seed_bytes)
	endian.unchecked_put_u32le(huge_hdr[12:16], 0xFFFF_FFFF)
	huge_pak := fmt.tprintf("%s/huge_count.pak", sandbox)
	_ = os.write_entire_file(huge_pak, huge_hdr)
	if ar, aok := catalog.pak_open(huge_pak, context.temp_allocator); aok {
		catalog.pak_close(&ar)
		testing.expect(t, false, "absurd entry_count must fail pak_open without OOM")
	}

	// Malformed / truncated / mutated HTSCN001 binary scene buffers.
	sf: engine.SceneFile
	sf.schema_version = engine.SCENE_SCHEMA_VERSION
	sf.root = 1
	tr := engine.Transform{local_id = 1, name = strings.clone("AdvRoot"), is_active = true, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}, render_layer = 1}
	append(&sf.transforms, tr)
	defer engine.scene_file_destroy(&sf)
	bin, bok := engine.scene_binary_encode(&sf)
	testing.expect(t, bok && len(bin) > engine.SCENE_BINARY_HEADER_SIZE, "seed HTSCN001 encode must succeed")
	if bok {
		defer delete(bin)

		// Truncation matrix across header and payload.
		for cut in 0 ..< min(len(bin), 64) {
			out_sf: engine.SceneFile
			if engine.scene_binary_decode(bin[:cut], &out_sf) {
				engine.scene_file_destroy(&out_sf)
				testing.expectf(t, false, "truncated HTSCN001 at byte %d decoded unexpectedly", cut)
			}
		}

		// Craft absurd u32 length fields inside payload to test bounds checking.
		rng_s := rand.create(0xBAD_5CE4E)
		rng := rand.default_random_generator(&rng_s)
		mut := make([]u8, len(bin), context.temp_allocator)
		for iter in 0 ..< 250 {
			copy(mut, bin)
			flips := 1 + int(rand.uint64(rng) % 4)
			for _ in 0 ..< flips {
				pos := 8 + int(rand.uint64(rng) % u64(len(mut) - 8))
				mut[pos] ~= u8(1 + (rand.uint64(rng) % 255))
			}
			if (iter % 5) == 0 && len(mut) > engine.SCENE_BINARY_HEADER_SIZE + 8 {
				off := engine.SCENE_BINARY_HEADER_SIZE + int(rand.uint64(rng) % u64(len(mut) - engine.SCENE_BINARY_HEADER_SIZE - 4))
				endian.unchecked_put_u32le(mut[off:off+4], 0x7FFF_FFFF)
			}
			out_sf: engine.SceneFile
			if engine.scene_binary_decode(mut, &out_sf) {
				engine.scene_file_destroy(&out_sf)
			}
		}
	}

	// Pathological Odin AST & Visual Script torture (deep nesting, NULs, invalid UTF-8).
	deep_open := strings.repeat("(", 2048, context.temp_allocator)
	deep_proc := fmt.tprintf("a :: proc() { if (((((true))))) { return } }\n%s", deep_open)
	bad_utf8_bytes := [?]u8{0xFF, 0xFE, 0x80, 'p', 'r', 'o', 'c', 0, '{', '}', 0xC0}
	bad_ast_inputs := [?]string{
		deep_open,
		"package p\nfn :: proc(a: int\x00) -> int { return /* unclosed `raw",
		string(bad_utf8_bytes[:]),
		deep_proc,
	}
	orig_alloc := context.allocator
	for src in bad_ast_inputs {
		_, _ = cs.check_odin_syntax_in_ram(src, false, context.temp_allocator)
		_, _ = cs.check_odin_syntax_in_ram(src, true, context.temp_allocator)
		_, _, _, _, _ = cs.parse_odin_proc_decl_header(src, context.temp_allocator)
		_, _, _, _ = cs.analyze_odin_scratch_snippet(src, context.temp_allocator)
		testing.expect(t, context.allocator.procedure == orig_alloc.procedure, "AST parser must preserve allocator on hostile input")
	}

	g: engine.Visual_Graph
	engine.vg_init_default_demo_graph(&g, "adv_hostile_vs")
	defer engine.vg_destroy_graph(&g)
	fn_uid := engine.vg_add_node(&g, .Odin_Function_Node, {200, 100}, "hostile")
	if fn_n := engine.vg_find_node(&g, fn_uid); fn_n != nil {
		for bad in bad_ast_inputs {
			_, _ = vs.apply_full_odin_proc_to_node(&g, fn_n, bad)
			src_out, _ := vs.transpile_graph_to_odin(&g, context.temp_allocator)
			testing.expect(t, utf8.valid_string(src_out) || len(src_out) == 0, "transpiler output must remain valid UTF-8")
		}
	}
}

// 4. Hammer `async_io` with rapid overlapping writes, coalescing checks, restart
//    lifecycle, and sync fallback when stopped.
@(test)
adversarial_async_io_coalescing_burst_and_restart_chaos :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	dir, _ := filepath.join({repo_root, "builds", fmt.tprintf("_adv_aio_%d", os.get_pid())}, context.temp_allocator)
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	defer _ = os.remove_all(dir)

	engine.async_io_init()
	defer engine.async_io_shutdown()

	hot_path, _ := filepath.join({dir, "nested", "hot_settings.json"}, context.temp_allocator)
	t_enqueue_start := time.now()
	for i in 0 ..< 500 {
		msg := fmt.tprintf(`{{"seq":%d}}`, i)
		ok := engine.async_io_write_file(hot_path, transmute([]u8)msg, ensure_dir = true, atomic = true)
		testing.expect(t, ok, "async_io_write_file must enqueue without blocking")
	}
	for j in 0 ..< 50 {
		p := fmt.tprintf("%s/batch_%d.txt", dir, j)
		msg := fmt.tprintf("BATCH_%d", j)
		testing.expect(t, engine.async_io_write_file(p, transmute([]u8)msg, ensure_dir = true, atomic = true), "distinct file enqueue must succeed")
	}
	enqueue_ms := time.duration_milliseconds(time.since(t_enqueue_start))
	testing.expectf(t, enqueue_ms < 50.0, "550 main-thread async_io enqueues stalled for %.2f ms", enqueue_ms)

	testing.expect(t, engine.async_io_flush(5 * time.Second), "async_io_flush timed out on burst")
	st := engine.async_io_stats()
	testing.expect(t, st.started, "async_io must report started before shutdown")
	testing.expect_value(t, st.pending, 0)
	testing.expect_value(t, st.failed, u64(0))
	testing.expectf(t, st.coalesced > 0, "expected rapid writes to same path to coalesce (coalesced=%d)", st.coalesced)

	disk_bytes, rerr := os.read_entire_file(hot_path, context.temp_allocator)
	testing.expectf(t, rerr == nil && string(disk_bytes) == `{"seq":499}`, "latest coalesced payload must win on disk (rerr=%v got=%q)", rerr, string(disk_bytes))

	// Shutdown -> synchronous fallback while stopped -> restart -> burst -> shutdown.
	engine.async_io_shutdown()
	sync_path, _ := filepath.join({dir, "sync_fallback.txt"}, context.temp_allocator)
	testing.expect(t, engine.async_io_write_file(sync_path, transmute([]u8)string("SYNC_FALLBACK_OK"), true, true), "sync fallback write while stopped must succeed")
	fb_bytes, ferr := os.read_entire_file(sync_path, context.temp_allocator)
	testing.expect(t, ferr == nil && string(fb_bytes) == "SYNC_FALLBACK_OK", "sync fallback bytes must land immediately")

	engine.async_io_init()
	testing.expect(t, engine.async_io_write_file(hot_path, transmute([]u8)string("{\"seq\":999}"), true, true), "restarted async_io enqueue must succeed")
	testing.expect(t, engine.async_io_flush(5 * time.Second), "restarted async_io_flush must succeed")
	disk2, rerr2 := os.read_entire_file(hot_path, context.temp_allocator)
	testing.expect(t, rerr2 == nil && string(disk2) == "{\"seq\":999}", "restarted worker must flush cleanly")
}

@(private = "file")
_Snap_Result_Job :: struct {
	sf:         engine.SceneFile,
	result_ptr: ^bool,
}

@(private = "file")
_snap_result_worker :: proc(raw: rawptr) {
	job := cast(^_Snap_Result_Job)raw
	if job == nil do return
	defer {
		engine.scene_file_destroy_with_allocator(&job.sf, runtime.default_allocator())
		free(job, runtime.default_allocator())
	}

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	data, bok := engine.scene_binary_encode(&job.sf)
	if !bok || len(data) <= engine.SCENE_BINARY_HEADER_SIZE do return
	defer delete(data, runtime.default_allocator())

	decoded: engine.SceneFile
	if !engine.scene_binary_decode(data, &decoded) do return
	defer engine.scene_file_destroy(&decoded)

	if decoded.root == job.sf.root && len(decoded.transforms) == len(job.sf.transforms) && len(decoded.nested_scenes) == len(job.sf.nested_scenes) {
		if job.result_ptr != nil {
			intrinsics.atomic_store_explicit(job.result_ptr, true, .Release)
		}
	}
}

// 5. Races IronLane background `scene_binary_encode` on `scene_snapshot_owned_file`
//    against aggressive main-thread scene edits & temp_allocator poisoning.
@(test)
adversarial_concurrent_async_scene_snapshot_vs_main_mutation_race :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	root_h := engine.Transform_Handle(tc.scene.root.handle)
	nodes := make([dynamic]engine.Transform_Handle, 0, 64)
	defer delete(nodes)
	for i in 0 ..< 60 {
		h := engine.transform_new(fmt.tprintf("RaceNode_%d", i), root_h)
		if tr := engine.pool_get(&tc.world.transforms, engine.Handle(h)); tr != nil {
			tr.position = {f32(i), 1.0, -f32(i)}
		}
		append(&nodes, h)
	}

	// Attach a NestedScene record with deep heap strings/overrides on the host scene.
	prefab_id, _ := uuid.read("11111111-2222-4333-8444-555555555555")
	ns := engine.NestedScene{
		local_id           = 777,
		local_id_in_parent = 777,
		source_prefab      = engine.Asset_GUID(prefab_id),
		transform_parent   = 0,
		host_breadcrumb_id = 0,
	}
	if rt := engine.pool_get(&tc.world.transforms, engine.Handle(root_h)); rt != nil {
		ns.transform_parent = rt.local_id
	}
	append(&ns.overrides, engine.Override{
		target        = engine.PPtr{guid = engine.Asset_GUID(prefab_id), local_id = 42},
		property_path = strings.clone("speed"),
		value         = engine.tlv_make_int(99),
	})
	append(&tc.scene.nested_scenes, ns)

	ROUNDS :: 25
	passed: [ROUNDS]bool
	batch_fence: core.Job_Fence

	for round in 0 ..< ROUNDS {
		sf, sok := engine.scene_snapshot_owned_file(tc.scene, runtime.default_allocator())
		testing.expect(t, sok, "scene_snapshot_owned_file must succeed")
		if !sok do continue

		job := new(_Snap_Result_Job, runtime.default_allocator())
		job^ = _Snap_Result_Job{
			sf         = sf,
			result_ptr = &passed[round],
		}
		core.job_dispatch(_snap_result_worker, job, &batch_fence, .Background)

		// Immediately mutate live scene/transforms & poison temp_allocator!
		for idx in 0 ..< 8 {
			target := nodes[(round * 7 + idx) % len(nodes)]
			if tr := engine.pool_get(&tc.world.transforms, engine.Handle(target)); tr != nil {
				delete(tr.name)
				tr.name = fmt.aprintf("Mutated_%d_%d", round, idx)
				tr.position.x += f32(round + 1) * 0.5
			}
		}
		extra := engine.transform_new("TransientSpawn", nodes[0])
		engine.transform_destroy(extra)
		if len(tc.scene.nested_scenes) > 0 && len(tc.scene.nested_scenes[0].overrides) > 0 {
			delete(tc.scene.nested_scenes[0].overrides[0].value)
			tc.scene.nested_scenes[0].overrides[0].value = engine.tlv_make_int(i64(round + 100))
		}

		free_all(context.temp_allocator)
		poison := make([]u8, 16384, context.temp_allocator)
		mem.set(raw_data(poison), 0xDD, len(poison))

		if (round % 4) == 3 {
			core.job_wait(&batch_fence, assist_bg = true)
		}
	}
	core.job_wait(&batch_fence, assist_bg = true)

	for i in 0 ..< ROUNDS {
		testing.expectf(t, passed[i], "background snapshot encode/decode round %d failed under mutation race", i)
	}
}

// 6. Simulates a mid-memcpy crash leaving `hdr.scene_seq` stuck odd on a real
//    Wolf Guard SHM vault, plus path/symlink chaos checks.
@(test)
adversarial_shm_stuck_seqlock_and_path_chaos :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		vault_name := fmt.tprintf("Local\\Haati_WD_AdvSeqlock_%d", os.get_pid())
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must succeed")
		if vok && vh != nil {
			closed := false
			defer if !closed do engine.wolf_guard_vault_close(vh)

			lids := [?]u64{10, 20}
			tabs := `[{"path":"main.odin","dirty":true}]`
			scene_bytes := "HTSCN_STUCK_TEST"
			ok_w := engine.wolf_guard_vault_write(vh, engine.Relaunch_SHM_Snapshot{
				has_scene_bytes = true,
				cam_pos         = {3, 4, 5},
				cam_yaw         = 45.0,
				selected_lids   = lids[:],
				scene_path      = "assets/adv.scene",
				scene_bytes     = transmute([]byte)scene_bytes,
			}, transmute([]byte)tabs)
			testing.expect(t, ok_w, "initial vault write must succeed")

			// Force Zone 2 `scene_seq` odd to simulate writer death mid-copy.
			hdr := engine.wolf_guard_vault_raw_header(vh)
			testing.expect(t, hdr != nil, "raw header must be non-nil")
			if hdr != nil {
				cur := intrinsics.atomic_load_explicit(&hdr.scene_seq, .Acquire)
				intrinsics.atomic_store_explicit(&hdr.scene_seq, cur | 1, .Release)
			}

			t0 := time.now()
			rsnap, rtabs, rok := engine.wolf_guard_vault_read_and_consume(vault_name, context.temp_allocator)
			elapsed_ms := time.duration_milliseconds(time.since(t0))
			engine.wolf_guard_vault_close(vh)
			closed = true

			testing.expectf(t, elapsed_ms < 50.0, "stuck seqlock reader spun too long: %.2f ms", elapsed_ms)
			testing.expect(t, rok, "reader must still recover coherent Zone 0 & Zone 1 when only Zone 2 is torn")
			testing.expect(t, !rsnap.has_scene_bytes, "torn odd-seqlock Zone 2 must be dropped cleanly")
			testing.expect_value(t, rsnap.scene_path, "assets/adv.scene")
			testing.expect_value(t, string(rtabs), tabs)
			engine.relaunch_shm_snapshot_destroy(&rsnap, context.temp_allocator)
		}
	}

	// Path/VFS chaos: missing files, dangling symlink cleanup, normalized dot-dot paths.
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	sandbox, _ := filepath.join({repo_root, "builds", fmt.tprintf("_adv_vfs_%d", os.get_pid())}, context.temp_allocator)
	common.remove_tree(sandbox)
	_ = os.make_directory_all(sandbox)
	defer common.remove_tree(sandbox)

	missing_p, _ := filepath.join({sandbox, "nonexistent", "dir", "Ghost.odin"}, context.temp_allocator)
	testing.expect(t, !engine.vfs_exists(missing_p), "vfs_exists must return false for missing nested files")
	_, rerr := engine.vfs_read_entire_file(missing_p, context.temp_allocator)
	testing.expect(t, rerr != nil, "vfs_read_entire_file must error cleanly on missing file")

	when ODIN_OS == .Linux {
		testing.expect(t, engine.paths_equal("/tmp/a/b/../c", "/tmp/a/c"), "Linux paths_equal must normalize parent segments")
		testing.expect(t, !engine.paths_equal("/tmp/Foo.odin", "/tmp/foo.odin"), "Linux paths_equal must stay case-sensitive")
	} else {
		testing.expect(t, engine.paths_equal("C:\\Game\\A\\..\\B\\Main.odin", "c:/game/b/main.odin"), "Win/Mac paths_equal must normalize and ignore case")
	}

	_ = engine.os_remove_dir_link(missing_p)
	link_target, _ := filepath.join({sandbox, "link_tgt"}, context.temp_allocator)
	link_src, _ := filepath.join({sandbox, "link_src"}, context.temp_allocator)
	_ = os.make_directory_all(link_target)
	link_created := engine.os_create_dir_link(link_src, link_target)
	testing.expect(t, link_created, "os_create_dir_link must create directory junction/symlink for dangling link test")
	if link_created {
		_ = os.remove_all(link_target)
		testing.expect(t, !engine.vfs_exists(fmt.tprintf("%s/missing.odin", link_src)), "dangling directory link must not panic VFS")
		testing.expect(t, engine.os_remove_dir_link(link_src), "os_remove_dir_link must remove dangling junction/symlink")
	}
}

// 7. Multi-page `core.Pool` ABA generation torture, double-destroy idempotence,
//    and pointer address stability across overflow slab growth.
@(test)
adversarial_pool_aba_slot_reuse_and_paged_overflow_stability :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expectf(t, len(track.allocation_map) == 0, "pool ABA torture leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "pool ABA torture triggered %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = prev_alloc

	Slot_Entry :: struct {
		h:   core.Handle,
		ptr: ^u64,
		val: u64,
	}

	p: core.Pool(u64, 64)
	core.pool_init(&p)
	defer core.pool_free(&p)

	N_INIT :: 2048
	live := make([dynamic]Slot_Entry, 0, N_INIT)
	defer delete(live)
	retired := make([dynamic]core.Handle, 0, 4096)
	defer delete(retired)

	for i in 0 ..< N_INIT {
		h, ptr := core.pool_create(&p)
		testing.expect(t, ptr != nil, "pool_create must return non-nil across multi-page growth")
		val := u64(i) * 0x9E37_79B9_7F4A_7C15 + 17
		if ptr != nil do ptr^ = val
		append(&live, Slot_Entry{h = h, ptr = ptr, val = val})
	}
	testing.expect_value(t, p.count, N_INIT)

	// Verify earlier inline/page pointers stayed completely address-stable across page allocations.
	for entry in live {
		cur := core.pool_get(&p, entry.h)
		testing.expect(t, cur == entry.ptr, "pool slot address must remain stable across page growth")
		testing.expect(t, cur != nil && cur^ == entry.val, "pool slot value must remain intact across page growth")
	}

	// Deterministic 4,000-step destroy/reallocate ABA churn + double-destroy torture.
	rng_s := rand.create(0xABA_F00D)
	rng := rand.default_random_generator(&rng_s)
	for step in 0 ..< 4000 {
		if len(live) > 64 && (rand.uint64(rng) & 1) == 0 {
			idx := int(rand.uint64(rng) % u64(len(live)))
			victim := live[idx]
			core.pool_destroy(&p, victim.h)
			testing.expect(t, !core.pool_valid(&p, victim.h), "destroyed handle must immediately fail pool_valid")
			testing.expect(t, core.pool_get(&p, victim.h) == nil, "destroyed handle must immediately return nil")
			append(&retired, victim.h)
			unordered_remove(&live, idx)
		} else {
			nh, nptr := core.pool_create(&p)
			val := u64(step) * 1315423911 + 99
			if nptr != nil do nptr^ = val
			append(&live, Slot_Entry{h = nh, ptr = nptr, val = val})
		}

		if (step % 250) == 0 && len(retired) > 0 {
			probe_cnt := min(len(retired), 32)
			for _ in 0 ..< probe_cnt {
				rh := retired[int(rand.uint64(rng) % u64(len(retired)))]
				testing.expect(t, !core.pool_valid(&p, rh), "stale ABA handle must stay invalid after slot reuse")
				testing.expect(t, core.pool_get(&p, rh) == nil, "stale ABA handle must return nil on pool_get")
			}
		}
	}

	testing.expect_value(t, p.count, len(live))
	visited := 0
	it := core.pool_iterator(&p)
	for val_ptr, h in core.pool_next(&it) {
		visited += 1
		testing.expect(t, core.pool_valid(&p, h) && val_ptr != nil, "pool_iterator must yield only live valid slots")
	}
	testing.expect_value(t, visited, len(live))
}

// 8. 540-hull World SDF + sparse u64 brickmap CPU build & giant floor fast-accept
//    no-hitch latency gate (headless CPU, zero GPU dependency).
@(test)
adversarial_world_sdf_and_brickmap_500_hull_no_hitch_gate :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	prev_gfx := engine.graphics_settings
	defer {
		engine.graphics_settings = prev_gfx
		engine.world_brickmap_reset()
		engine.world_sdf_reset()
	}

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer physics3d.physics_shutdown()

	engine.graphics_settings.gi_solver_mode = .Cascaded_SDFGI
	engine.graphics_settings.world_sdf_enabled = true
	engine.world_sdf_reset()
	engine.world_brickmap_reset()

	for vi in 0 ..< 15 {
		vx := f32(vi % 5) * 8.0 - 16.0
		vz := f32(vi / 5) * 8.0 - 8.0
		h := engine.transform_new("Adv_SDF_Block")
		engine.transform_set_world_position(h, {vx, 0, vz})
		_, comp_ptr := engine.transform_add_comp(h, .CSGVolume)
		if vol := cast(^cad_csg.CSGVolume)comp_ptr; vol != nil {
			for bi in 0 ..< 36 {
				bx := f32(bi % 6) * 1.15 - 2.8
				bz := f32(bi / 6) * 1.15 - 2.8
				_ = cad_csg.csg_volume_add_brush(vol, "Pillar", .Add, .Box, {bx, 0.8, bz}, {0.42, 1.6, 0.42}, 0, {180, 185, 190, 255}, false, true)
			}
			cad_csg.csg_volume_rebuild(vol)
		}
	}

	t_sdf0 := time.tick_now()
	engine.world_sdf_update({0, 1.5, 0}, .Game)
	sdf_ms := time.duration_milliseconds(time.tick_since(t_sdf0))

	_, hulls := engine.world_sdf_stats()
	testing.expectf(t, hulls >= 500 && hulls <= gfx.WORLD_SDF_MAX_HULLS,
		"expected 500..%d CSG hulls in World_SDF (got %d)", gfx.WORLD_SDF_MAX_HULLS, hulls)
	testing.expectf(t, sdf_ms < 50.0, "540-hull World_SDF + brickmap CPU update hitched for %.2f ms (limit 50ms)", sdf_ms)

	bricks, super_cells, bm_ms := engine.world_brickmap_stats()
	testing.expectf(t, bricks >= 200 && bricks <= gfx.BRICKMAP_MAX_BRICKS,
		"expected 200..%d active bricks for 540 hulls (got %d)", gfx.BRICKMAP_MAX_BRICKS, bricks)
	testing.expect(t, super_cells > 0, "expected active super-cells > 0")
	testing.expectf(t, bm_ms < 25.0, "540-hull brickmap CPU build hitched for %.2f ms (limit 25ms)", bm_ms)

	// Giant 40x8x40m OBB interior fast-accept must stay < 15ms.
	giant_floor := gfx.SDF_OBB{
		center_pad   = {0.0, -4.0, 0.0, 0.0},
		axis_x_hx    = {1, 0, 0, 20.0},
		axis_y_hy    = {0, 1, 0, 4.0},
		axis_z_hz    = {0, 0, 1, 20.0},
		albedo_rough = {0.6, 0.6, 0.6, 0.8},
	}
	engine.world_brickmap_rebuild({-51.2, -25.6, -51.2}, []gfx.SDF_OBB{giant_floor}, nil, nil, nil)
	_, _, floor_ms := engine.world_brickmap_stats()
	testing.expectf(t, floor_ms < 15.0, "giant 40x8x40m OBB brickmap interior fast-accept hitched for %.2f ms (limit 15ms)", floor_ms)
}

// 9. Deterministic 200-step randomized undo/redo/hierarchy/component churn under
//    Tracking_Allocator asserting zero leaks, zero bad frees, and cycle-free hierarchy.
@(test)
adversarial_undo_prefab_churn_and_tracking_allocator_torture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(common.TestCtx)
	defer free(tc)
	s := common.setup_undo(tc)
	context.user_ptr = &tc.uc
	defer common.teardown_undo(tc, s)

	root_h := engine.Transform_Handle(tc.scene.root.handle)
	pool := make([dynamic]engine.Transform_Handle, 0, 32)
	defer delete(pool)
	for i in 0 ..< 6 {
		h := engine.transform_new(fmt.tprintf("ChurnSeed_%d", i), root_h)
		append(&pool, h)
	}

	rng_s := rand.create(0xD0_7012_2026)
	rng := rand.default_random_generator(&rng_s)

	for step in 0 ..< 200 {
		free_all(context.temp_allocator)
		op := int(rand.uint64(rng) % 7)

		switch op {
		case 0: // Create child transform under random live parent
			parent := root_h
			for _ in 0 ..< 4 {
				cand := pool[int(rand.uint64(rng) % u64(len(pool)))]
				if engine.pool_valid(&tc.world.transforms, engine.Handle(cand)) {
					parent = cand
					break
				}
			}
			ch := engine.transform_new(fmt.tprintf("Churn_%d", step), parent)
			undo.record_create(ch, parent)
			append(&pool, ch)

		case 1: // Reparent random live transform (rejecting self/cycles)
			if len(pool) >= 2 {
				child := pool[int(rand.uint64(rng) % u64(len(pool)))]
				new_p := pool[int(rand.uint64(rng) % u64(len(pool)))]
				is_anc := false
				if engine.pool_valid(&tc.world.transforms, engine.Handle(new_p)) {
					anc := new_p
					for _ in 0 ..< 512 {
						if anc == child {
							is_anc = true
							break
						}
						ap := engine.pool_get(&tc.world.transforms, engine.Handle(anc))
						if ap == nil || !engine.pool_valid(&tc.world.transforms, ap.parent.handle) do break
						anc = engine.Transform_Handle(ap.parent.handle)
					}
				}
				if child != new_p &&
				   engine.pool_valid(&tc.world.transforms, engine.Handle(child)) &&
				   engine.pool_valid(&tc.world.transforms, engine.Handle(new_p)) &&
				   !is_anc {
					tr := engine.pool_get(&tc.world.transforms, engine.Handle(child))
					old_p := engine.Transform_Handle(tr.parent.handle)
					old_idx := engine.transform_get_sibling_index(child)
					engine.transform_set_parent(child, new_p)
					new_idx := engine.transform_get_sibling_index(child)
					undo.record_reparent(child, old_p, new_p, old_idx, new_idx)
				}
			}

		case 2: // Edit position on live transform
			cand := pool[int(rand.uint64(rng) % u64(len(pool)))]
			if tr := engine.pool_get(&tc.world.transforms, engine.Handle(cand)); tr != nil {
				target := undo.make_transform_target(cand, offset_of(engine.Transform, position), typeid_of([3]f32))
				old_j := undo.capture_json(&tr.position, typeid_of([3]f32))
				tr.position = {f32(step), f32(step % 11), -f32(step % 7)}
				new_j := undo.capture_json(&tr.position, typeid_of([3]f32))
				undo.push_value(s, target, old_j, new_j)
			}

		case 3: // Add or edit Light component
			cand := pool[int(rand.uint64(rng) % u64(len(pool)))]
			if tr := engine.pool_get(&tc.world.transforms, engine.Handle(cand)); tr != nil {
				_, existing := engine.transform_get_comp(cand, engine.Light)
				if existing == nil {
					owned, _ := engine.transform_add_comp(cand, .Light)
					undo.record_add_component(cand, owned.handle, len(tr.components) - 1)
				} else {
					owned, lt := engine.transform_get_comp(cand, engine.Light)
					if lt != nil {
						undo.push_component_owner(owned.handle)
						e := undo.edit_begin(owned.handle, &lt.intensity, typeid_of(f32))
						lt.intensity = f32(step % 10) + 0.5
						undo.edit_end(&e)
						undo.pop_owner()
					}
				}
			}

		case 4: // Undo
			if undo.can_undo(s) {
				testing.expect(t, undo.apply_undo(s), "apply_undo must succeed cleanly during churn")
			}

		case 5: // Redo
			if undo.can_redo(s) {
				testing.expect(t, undo.apply_redo(s), "apply_redo must succeed cleanly during churn")
			}

		case 6: // Delete a live non-root node via fused record_delete
			if len(pool) > 3 {
				cand := pool[int(rand.uint64(rng) % u64(len(pool)))]
				if engine.pool_valid(&tc.world.transforms, engine.Handle(cand)) {
					undo.record_delete(cand)
				}
			}
		}

		// Invariant check: every live transform in pool must terminate parent walk cleanly (no cycles).
		it := engine.pool_iterator(&tc.world.transforms)
		for tr, _ in engine.pool_next(&it) {
			depth := 0
			cur := tr.parent.handle
			for cur != (engine.Handle{}) && depth < 512 {
				pt := engine.pool_get(&tc.world.transforms, cur)
				if pt == nil do break
				cur = pt.parent.handle
				depth += 1
			}
			testing.expect(t, depth < 512, "hierarchy parent chain must never contain a cycle")
		}
	}

	// Drain all undos then all redos to verify full reversibility without leaks or crashes.
	for undo.can_undo(s) {
		testing.expect(t, undo.apply_undo(s), "final undo drain must succeed")
	}
	for undo.can_redo(s) {
		testing.expect(t, undo.apply_redo(s), "final redo drain must succeed")
	}
}
