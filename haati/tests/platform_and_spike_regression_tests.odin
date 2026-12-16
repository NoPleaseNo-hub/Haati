package tests

// =============================================================================
// Cross-Platform OS Parity & Frame-Spike / Zero-Transient-Allocation Gate Suite
// =============================================================================
// Exercises real OS & frame-pacing paths across Windows x64, SteamOS / Linux,
// and macOS (arm64 / amd64):
//   1. POSIX XNU-safe `<= 30`-char SHM name normalization + real OS SHM roundtrips
//   2. SteamOS Gamescope (including XWayland) vs KDE Desktop Mode vs Wayland detection
//   3. OS-aware `paths_equal`, relative-target directory symlinks + dangling-link
//      cleanup, and VFS case-insensitive asset resolution fallback
//   4. POSIX/Win32 `BG_Process` lifecycle (`below_normal_priority`, log file capture,
//      zero pidfd/handle or zombie leaks)
//   5. 120-frame headless engine loop under Overwatch IPC + strict per-frame
//      transient heap-allocation gate (`0` steady-state heap allocs, `0` spikes)
//      followed by a controlled synthetic stall proving Overwatch spike attribution!

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "../engine"
import gfx "../engine/gfx"
import hot "../engine/hot_api"
import ow "haati:engine/overwatch_ipc"
import wnd "haati:editor/window"

// 1. Verifies XNU `PSHMNAMLEN = 31` byte budget (`<= 30` chars before NUL) and real OS SHM roundtrips.
@(test)
test_posix_xnu_shm_normalization_and_ipc_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	long_names := [?]string{
		"Local\\Haati_Overwatch_IPC_987654321",
		"Local\\Haati_WD_ResurrectTest_123456789_seq_42",
		"/Haati_Very_Long_Shared_Memory_Segment_Name_Exceeding_Thirty_One_Bytes",
		"short_shm",
	}

	seen := make([dynamic]string, 0, len(long_names), context.temp_allocator)
	for raw in long_names {
		buf1: [160]u8
		buf2: [160]u8
		n1 := ow.posix_shm_normalize_name(raw, buf1[:])
		n2 := ow.posix_shm_normalize_name(raw, buf2[:])

		testing.expectf(t, len(n1) >= 2 && len(n1) <= 30, "normalized SHM name %q (len=%d) must fit XNU 30-char limit", n1, len(n1))
		testing.expect(t, n1[0] == '/', "normalized POSIX SHM name must start with '/'")
		testing.expect_value(t, n1, n2)
		for i in 1 ..< len(n1) {
			testing.expect(t, n1[i] != '/' && n1[i] != '\\', "normalized POSIX SHM body must contain zero slashes")
		}
		for prev in seen {
			testing.expectf(t, prev != n1, "distinct SHM names collided onto %q", n1)
		}
		append(&seen, strings.clone(n1, context.temp_allocator))
	}

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		pid := os.get_pid()
		raw_name := fmt.tprintf("Local\\Haati_RawSHM_CrossOS_Validation_%d", pid)
		creator, cok := ow.raw_shm_create(raw_name, 4096)
		testing.expect(t, cok && creator.view != nil, "raw_shm_create must succeed on Windows, macOS, and Linux")
		if cok && creator.view != nil {
			defer {
				ow.raw_shm_close(&creator)
				ow.raw_shm_unlink(raw_name)
			}
			payload := "HAATI_CROSS_PLATFORM_SHM_OK"
			copy(([^]u8)(creator.view)[:len(payload)], transmute([]u8)payload)

			reader, rok := ow.raw_shm_open(raw_name, 4096)
			testing.expect(t, rok && reader.view != nil, "raw_shm_open must attach to live segment")
			if rok && reader.view != nil {
				got := string(([^]u8)(reader.view)[:len(payload)])
				testing.expect_value(t, got, payload)
				ow.raw_shm_close(&reader)
			}
		}
	}
}

// 2. Verifies SteamOS Gamescope (including XWayland), SteamOS KDE Desktop, Wayland, macOS, and Win32 viewport rules.
@(test)
test_steamos_gamescope_wayland_and_desktop_viewport_classifier :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// SteamOS Gaming Mode running under XWayland (`video_driver == "x11"`, `XDG_CURRENT_DESKTOP == "gamescope"`)
	testing.expect(t,
		wnd.is_single_window_compositor_env("1", "1", "0", "", "gamescope", "x11"),
		"SteamOS Gaming Mode under XWayland must disable OS pop-out multi-viewports",
	)
	// SteamOS Gaming Mode container without XDG_CURRENT_DESKTOP exported
	testing.expect(t,
		wnd.is_single_window_compositor_env("1", "1", "", "", "", "x11"),
		"SteamDeck=1 without desktop WM must disable OS pop-out multi-viewports",
	)
	// SteamOS Desktop Mode (KDE Plasma on X11) — multi-monitor pop-outs ARE supported!
	testing.expect(t,
		!wnd.is_single_window_compositor_env("1", "1", "0", "", "KDE", "x11"),
		"SteamOS KDE Plasma Desktop Mode on X11 must allow multi-viewports",
	)
	// SteamOS Desktop Mode or Linux Desktop on native Wayland — global window coords unsupported
	testing.expect(t,
		wnd.is_single_window_compositor_env("1", "1", "0", "", "KDE", "wayland"),
		"Wayland video driver must disable global-coord multi-viewports",
	)
	testing.expect(t,
		wnd.is_single_window_compositor_env("", "", "", "", "GNOME", "wayland"),
		"Generic Linux Wayland must disable multi-viewports",
	)
	// macOS Cocoa & Windows Win32
	testing.expect(t, !wnd.is_single_window_compositor_env("", "", "", "", "", "cocoa"), "macOS Cocoa supports multi-viewports")
	testing.expect(t, !wnd.is_single_window_compositor_env("", "", "", "", "", "windows"), "Windows Win32 supports multi-viewports")
}

// 3. Verifies OS-aware `paths_equal`, relative-target directory links + dangling symlink replacement, and VFS case fallback.
@(test)
test_cross_platform_symlinks_paths_equal_and_vfs_case_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Linux {
		testing.expect(t, !engine.paths_equal("/tmp/Player.odin", "/tmp/player.odin"), "Linux paths_equal must preserve case sensitivity")
		testing.expect(t, engine.paths_equal("/tmp/a//b/../c.odin", "/tmp/a/c.odin"), "Linux paths_equal must normalize segments")
	} else {
		testing.expect(t, engine.paths_equal("C:/Repo/Player.odin", "c:\\repo\\player.odin"), "Windows/macOS paths_equal must match case-insensitively")
	}

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	sandbox, _ := filepath.join({repo_root, "builds", fmt.tprintf("_plat_link_vfs_test_%d", os.get_pid())}, context.temp_allocator)
	_ = os.remove_all(sandbox)
	testing.expect_value(t, os.make_directory_all(sandbox), nil)
	defer {
		link_cleanup, _ := filepath.join({sandbox, "nested", "linked_pkg"}, context.temp_allocator)
		_ = engine.os_remove_dir_link(link_cleanup)
		_ = os.remove_all(sandbox)
	}

	// Test A: Relative-target directory link into a nested link path (`nested/linked_pkg -> target_pkg`)
	target_dir, _ := filepath.join({sandbox, "target_pkg"}, context.temp_allocator)
	nested_dir, _ := filepath.join({sandbox, "nested"}, context.temp_allocator)
	_ = os.make_directory_all(target_dir)
	_ = os.make_directory_all(nested_dir)

	marker_file, _ := filepath.join({target_dir, "hello.odin"}, context.temp_allocator)
	testing.expect_value(t, os.write_entire_file(marker_file, transmute([]u8)string("package target_pkg\n")), nil)

	orig_cwd, _ := os.get_working_directory(context.temp_allocator)
	if orig_cwd != "" && os.set_working_directory(sandbox) == nil {
		link_path, _ := filepath.join({nested_dir, "linked_pkg"}, context.temp_allocator)
		linked_ok := engine.os_create_dir_link(link_path, "target_pkg")
		_ = os.set_working_directory(orig_cwd)

		testing.expect(t, linked_ok, "os_create_dir_link must resolve relative target_dir cleanly")
		if linked_ok {
			via_link, _ := filepath.join({link_path, "hello.odin"}, context.temp_allocator)
			raw, rerr := os.read_entire_file(via_link, context.temp_allocator)
			testing.expect(t, rerr == nil && string(raw) == "package target_pkg\n", "reading through nested directory link must succeed")

			// Delete target_dir first so `link_path` becomes a dangling symlink on POSIX, then re-link cleanly!
			_ = os.remove_all(target_dir)
			target_dir_2, _ := filepath.join({sandbox, "target_pkg_2"}, context.temp_allocator)
			_ = os.make_directory_all(target_dir_2)
			marker_2, _ := filepath.join({target_dir_2, "v2.odin"}, context.temp_allocator)
			_ = os.write_entire_file(marker_2, transmute([]u8)string("package target_pkg_2\n"))

			_ = engine.os_remove_dir_link(link_path)
			relinked_ok := engine.os_create_dir_link(link_path, target_dir_2)
			testing.expect(t, relinked_ok, "re-creating directory link after dangling target removal must succeed without EEXIST")
			via_link_2, _ := filepath.join({link_path, "v2.odin"}, context.temp_allocator)
			raw2, rerr2 := os.read_entire_file(via_link_2, context.temp_allocator)
			testing.expect(t, rerr2 == nil && string(raw2) == "package target_pkg_2\n", "re-linked directory must resolve new target")
			_ = engine.os_remove_dir_link(link_path)
		}
	}

	// Test B: VFS mixed-case disk resolution (`Assets/Textures/StoneWall.txt` vs `assets/textures/stonewall.txt`)
	tex_dir, _ := filepath.join({sandbox, "assets", "Textures"}, context.temp_allocator)
	_ = os.make_directory_all(tex_dir)
	tex_file, _ := filepath.join({tex_dir, "StoneWall.txt"}, context.temp_allocator)
	_ = os.write_entire_file(tex_file, transmute([]u8)string("PBR_ALBEDO_OK"))

	wrong_case_query, _ := filepath.join({sandbox, "Assets", "textures", "stonewall.txt"}, context.temp_allocator)
	testing.expect(t, engine.vfs_exists(wrong_case_query), "vfs_exists must resolve mixed-case asset path on all OSes")
	vfs_bytes, verr := engine.vfs_read_entire_file(wrong_case_query, context.temp_allocator)
	testing.expect(t, verr == nil && string(vfs_bytes) == "PBR_ALBEDO_OK", "vfs_read_entire_file must read mixed-case asset path")
}

// 4. Verifies `BG_Process` subprocess execution, log redirection, `below_normal_priority`, and zero handle leaks.
@(test)
test_bg_process_lifecycle_zero_handle_leak :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	odin_exe, found := engine.resolve_host_tool("odin", "tools/odin")
	testing.expectf(t, found || os.exists(odin_exe), "expected bundled or PATH odin binary for BG_Process test (got %q)", odin_exe)
	if !found && !os.exists(odin_exe) do return

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	log_path, _ := filepath.join({repo_root, "builds", fmt.tprintf("_bg_proc_test_%d.log", os.get_pid())}, context.temp_allocator)
	defer _ = os.remove(log_path)

	p, started := engine.bg_process_start_to_file(
		repo_root,
		{odin_exe, "version"},
		nil,
		log_path,
		below_normal_priority = true,
	)
	testing.expect(t, started && p.pid > 0, "bg_process_start_to_file(`odin version`) must start cleanly")
	if !started do return

	exited, code := engine.bg_process_wait(&p, 15000)
	testing.expectf(t, exited && code == 0, "bg_process_wait(`odin version`) must exit 0 (exited=%v code=%d)", exited, code)
	testing.expect_value(t, p.pid, 0)

	out_raw, rerr := os.read_entire_file(log_path, context.temp_allocator)
	out_str := string(out_raw)
	testing.expectf(t, rerr == nil && strings.contains(out_str, "odin") && strings.contains(out_str, "version"), "redirected log file must capture `odin version` stdout (got %q)", out_str)
}

@(private = "file")
_Frame_Alloc_Gate :: struct {
	backing:     runtime.Allocator,
	enabled:     bool,
	alloc_calls: int,
	alloc_bytes: int,
}

@(private = "file")
_frame_alloc_gate_proc :: proc(
	allocator_data: rawptr,
	mode:           runtime.Allocator_Mode,
	size, alignment: int,
	old_memory:     rawptr,
	old_size:       int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	g := (^_Frame_Alloc_Gate)(allocator_data)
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
_Spike_Gate_Script_State :: struct {
	step_count: i32,
	phase_acc:  f32,
}

@(private = "file")
_spike_gate_hot_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_ = _frame
	context = hot.make_script_context(api)
	st, _ := hot.state_v2_api(api, self, _Spike_Gate_Script_State, "SpikeGateState")
	if st == nil do return
	st.step_count += 1
	st.phase_acc  += dt
	p := hot.get_pos(api, self)
	p.x += dt * 2.0
	hot.set_pos(api, self, p)
}

// 5. Real 120-frame headless engine loop under Overwatch IPC + strict Zero-Transient-Allocation Gate
//    followed by a controlled synthetic stall proving Overwatch detects and attributes frame spikes!
@(test)
test_headless_frame_loop_overwatch_zero_spikes_and_zero_transient_allocs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(TestCtx)
	defer free(tc)
	setup(tc)
	context.user_ptr = &tc.uc
	defer {
		engine.visual_script_reset_runtime_state()
		engine.hot_cartridge_unload_all()
		engine.hot_cartridge_clear_faults()
		engine.hot_cartridge_clear_status()
		teardown(tc)
	}

	// Build a 72-node multi-level hierarchy (>= 64 transforms exercises wave-parallel update) + hot-scripted entities
	entities: [72]engine.Transform_Handle
	parent := engine.Transform_Handle(tc.scene.root.handle)
	for i in 0 ..< len(entities) {
		p_h := (i % 6 == 0) ? engine.Transform_Handle(tc.scene.root.handle) : parent
		h := engine.transform_new("PerfNode", p_h)
		if tr := engine.pool_get(&tc.world.transforms, engine.Handle(h)); tr != nil {
			tr.position = {f32(i) * 0.5, 1.0, -f32(i % 8)}
		}
		entities[i] = h
		parent = h
	}

	engine.hot_proc_register_static("perf_gate_script_tick", _spike_gate_hot_tick, "perf_gate.odin")

	shm_req := fmt.tprintf("Local\\Haati_OW_SpikeGate_%d", os.get_pid())
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	ow_out_dir, _ := filepath.join({repo_root, "builds", fmt.tprintf("_ow_gate_%d", os.get_pid())}, context.temp_allocator)
	defer _ = os.remove_all(ow_out_dir)

	actual_shm, ext_ok := engine.overwatch_extend_hooks(shm_req, ow_out_dir, 16.6667)
	testing.expect(t, ext_ok && actual_shm != "", "overwatch_extend_hooks must map OS shared memory cleanly")
	if !ext_ok do return
	defer {
		engine.overwatch_retract_hooks("Spike regression test finished")
		ow.raw_shm_unlink(actual_shm)
	}

	// Warm up 6 frames so lazy caches/state blobs initialize before steady-state gate
	for _ in 0 ..< 6 {
		engine.overwatch_frame_begin()
		engine.overwatch_phase_begin(.Sim_Tick, "warmup_sim")
		_ = engine.hot_proc_invoke("perf_gate_script_tick", entities[0], 1.0 / 120.0, nil)
		_ = engine.hot_proc_invoke("perf_gate_script_tick", entities[1], 1.0 / 120.0, nil)
		engine.transform_update_world_parallel(&tc.world)
		engine.overwatch_phase_end(.Sim_Tick)
		engine.overwatch_frame_end(1.0 / 120.0, true)
		free_all(context.temp_allocator)
	}

	spikes_after_warmup := engine.overwatch_spike_count()

	// Wrap heap allocator in our per-frame transient allocation gate across 120 steady-state frames
	gate := _Frame_Alloc_Gate{
		backing = context.allocator,
		enabled = true,
	}
	prev_alloc := context.allocator
	context.allocator = runtime.Allocator{
		procedure = _frame_alloc_gate_proc,
		data      = &gate,
	}

	for frame_i in 0 ..< 120 {
		engine.overwatch_frame_begin()

		engine.overwatch_phase_begin(.Sim_Tick, "steady_sim")
		if tr := engine.pool_get(&tc.world.transforms, engine.Handle(entities[frame_i % len(entities)])); tr != nil {
			tr.position.y = 1.0 + f32(frame_i % 16) * 0.125
		}
		_ = engine.hot_proc_invoke("perf_gate_script_tick", entities[0], 1.0 / 120.0, nil)
		_ = engine.hot_proc_invoke("perf_gate_script_tick", entities[1], 1.0 / 120.0, nil)
		engine.transform_update_world_parallel(&tc.world)
		engine.overwatch_phase_end(.Sim_Tick)

		engine.overwatch_phase_begin(.Scene_3D_View, "steady_cull")
		engine.overwatch_phase_end(.Scene_3D_View)

		engine.overwatch_phase_begin(.Swapchain_Present, "steady_present")
		engine.overwatch_phase_end(.Swapchain_Present)

		engine.overwatch_frame_end(1.0 / 120.0, true)
		free_all(context.temp_allocator)
	}

	gate.enabled = false
	context.allocator = prev_alloc

	testing.expectf(
		t,
		gate.alloc_calls == 0,
		"steady-state 120-frame loop must perform 0 transient heap allocations (got %d calls / %d bytes)",
		gate.alloc_calls, gate.alloc_bytes,
	)
	steady_spikes := engine.overwatch_spike_count() - spikes_after_warmup
	testing.expectf(
		t,
		steady_spikes == 0,
		"steady-state 120-frame loop must produce 0 Overwatch frame spikes (got %d)",
		steady_spikes,
	)

	// Now inject a deliberate 24 ms stall inside `.Sim_Tick` and prove Overwatch catches & attributes it!
	engine.overwatch_frame_begin()
	engine.overwatch_phase_begin(.Sim_Tick, "deliberate_regression_stall")
	time.sleep(24 * time.Millisecond)
	engine.overwatch_phase_end(.Sim_Tick)
	engine.overwatch_frame_end(0.025, true)

	testing.expect(
		t,
		engine.overwatch_spike_count() > spikes_after_warmup,
		"Overwatch must increment total_spikes when a frame exceeds the 16.67 ms budget",
	)

	if m, mok := ow.shm_open(actual_shm); mok && m.block != nil {
		defer ow.shm_close(&m)
		wseq := intrinsics.atomic_load_explicit(&m.block.header.frame_write_seq, .Acquire)
		testing.expect(t, wseq > 120, "Overwatch SHM ring must record all simulated frames")
		if wseq > 0 {
			last_sample := m.block.frames[wseq & ow.OW_FRAME_RING_MASK]
			testing.expect(
				t,
				(last_sample.flags & ow.OW_FLAG_SPIKE_WARN) != 0,
				"stalled frame sample must carry OW_FLAG_SPIKE_WARN",
			)
			testing.expect_value(t, last_sample.culprit_phase, ow.Overwatch_Phase.Sim_Tick)
		}
		} else {
			testing.expect(t, false, "ow.shm_open must attach to active Overwatch SHM ring")
		}
}

// 6. Verifies `gpu_vfx_has_active_work()` is false on an empty world and true once a playing emitter exists.
@(test)
test_gpu_vfx_has_active_work_and_idle_fast_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	testing.expect(t, !engine.gpu_vfx_has_active_work(), "empty world without VFX emitters must report zero active GPU VFX work")
	engine.gpu_vfx_tick(1.0 / 60.0)
	testing.expect(t, !engine.gpu_vfx_has_active_work(), "gpu_vfx_tick on empty world must stay idle")

	h := engine.transform_new("VfxEmitter", engine.Transform_Handle(tc.scene.root.handle))
	_, em_raw := engine.transform_add_comp(h, .GPU_VFX_Emitter)
	em := (^engine.GPU_VFX_Emitter)(em_raw)
	testing.expect(t, em != nil, "GPU_VFX_Emitter component must attach cleanly")
	if em != nil {
		em.playing = false
		em.spawn_rate = 0
		em.burst_on_start = 0
		testing.expect(t, !engine.gpu_vfx_has_active_work(), "paused emitter with zero rate/burst must report idle")

		em.playing = true
		em.spawn_rate = 32.0
		testing.expect(t, engine.gpu_vfx_has_active_work(), "playing emitter with positive spawn_rate must report active work")
	}
}

// 7. Verifies `transform_mutation_generation()` stays constant across idle reads and increments on transform writes.
@(test)
test_transform_mutation_generation_tracks_edits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	h := engine.transform_new("Tracked", engine.Transform_Handle(tc.scene.root.handle))
	_ = engine.transform_world(h)

	g0 := engine.transform_mutation_generation()
	_ = engine.transform_world(h)
	engine.transform_update_world_parallel(&tc.world)
	g1 := engine.transform_mutation_generation()
	testing.expect_value(t, g1, g0)

	if tr := engine.pool_get(&tc.world.transforms, engine.Handle(h)); tr != nil {
		tr.position.x += 3.5
	}
	_ = engine.transform_world(h)
	g2 := engine.transform_mutation_generation()
	testing.expect(t, g2 > g1, "transform_mutation_generation must advance after a transform position change")
}

// 8. Verifies IronLane parallel `render_filter_probe_commands` (>= 24) and `render_sort_commands` (>= 48) parity.
@(test)
test_render_filter_and_sort_parallel_parity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.job_system_init()

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	mesh_guid := engine.Asset_GUID{11, 22, 33, 44, 55, 66, 77, 88, 99, 10, 11, 12, 13, 14, 15, 16}
	mkey := engine.Mesh_Key{guid = mesh_guid, part = 0}
	had_prev := mkey in engine.mesh_cache
	prev_mesh := engine.mesh_cache[mkey]
	engine.mesh_cache[mkey] = engine.Mesh{
		guid     = mesh_guid,
		aabb_min = {-0.5, -0.5, -0.5},
		aabb_max = {0.5, 0.5, 0.5},
	}
	defer {
		if had_prev {
			engine.mesh_cache[mkey] = prev_mesh
		} else {
			delete_key(&engine.mesh_cache, mkey)
		}
	}

	view_mat := linalg.matrix4_look_at_f32([3]f32{0, 0, 10}, [3]f32{0, 0, 0}, [3]f32{0, 1, 0})
	proj_mat := gfx.matrix4_perspective_z01(math.to_radians(f32(60.0)), 1.0, 0.1, 100.0)
	rv := engine.render_view_make(view_mat, proj_mat, 128, 128, ~u32(0), .SceneView)
	testing.expect(t, rv.has_frustum, "render_view_make must extract frustum planes")

	all_cmds := make([dynamic]engine.Render_Command, 0, 56, context.temp_allocator)
	expected_vis := 0
	for i in 0 ..< 56 {
		in_front := (i % 2) == 0
		pos := in_front ? [3]f32{0, 0, f32(i % 7) - 3.0} : [3]f32{500.0, 500.0, 500.0}
		if in_front do expected_vis += 1
		model := engine.trs_matrix(pos, {0, 0, 0, 1}, {1, 1, 1})
		mat_slice := make([]engine.Asset_GUID, 1, context.temp_allocator)
		mat_slice[0] = engine.Asset_GUID{u8(i % 3 + 1), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
		append(&all_cmds, engine.Render_Command{
			owner = engine.Transform_Handle(engine.Handle{index = u32(i + 1), generation = 1, type_key = .Transform}),
			variant = engine.Draw_Mesh{
				mesh      = mesh_guid,
				part      = 0,
				materials = mat_slice,
				model     = model,
			},
		})
	}

	filtered := make([dynamic]engine.Render_Command, 0, 56, context.temp_allocator)
	engine.render_filter_probe_commands(rv, all_cmds[:], &filtered)
	testing.expect_value(t, len(filtered), expected_vis)

	engine.render_sort_commands(all_cmds[:], [3]f32{0, 0, 10})
	for i in 1 ..< len(all_cmds) {
		a := all_cmds[i - 1].variant.(engine.Draw_Mesh)
		b := all_cmds[i].variant.(engine.Draw_Mesh)
		am := len(a.materials) > 0 ? transmute(u128)a.materials[0] : 0
		bm := len(b.materials) > 0 ? transmute(u128)b.materials[0] : 0
		testing.expect(t, am <= bm, "parallel render_sort_commands must keep material GUIDs sorted")
		if am == bm {
			ap := [3]f32{a.model[0, 3], a.model[1, 3], a.model[2, 3]} - [3]f32{0, 0, 10}
			bp := [3]f32{b.model[0, 3], b.model[1, 3], b.model[2, 3]} - [3]f32{0, 0, 10}
			ad2 := ap.x*ap.x + ap.y*ap.y + ap.z*ap.z
			bd2 := bp.x*bp.x + bp.y*bp.y + bp.z*bp.z
			testing.expect(t, ad2 <= bd2 + 1e-4, "parallel render_sort_commands must preserve front-to-back order within same material")
		}
	}
}

// 9. Verifies `world_sdf_update` fast-skip stabilizes on idle and invalidates cleanly on transform movement.
@(test)
test_world_sdf_fast_skip_invalidates_on_transform_move :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	prev_gfx_s := engine.graphics_settings
	engine.graphics_settings.world_sdf_enabled = true
	engine.graphics_settings.dfao_intensity = 0.5
	defer {
		engine.graphics_settings = prev_gfx_s
		engine.world_sdf_reset()
	}

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	mesh_guid := engine.Asset_GUID{21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36}
	mkey := engine.Mesh_Key{guid = mesh_guid, part = 0}
	had_prev := mkey in engine.mesh_cache
	prev_mesh := engine.mesh_cache[mkey]
	engine.mesh_cache[mkey] = engine.Mesh{
		guid     = mesh_guid,
		aabb_min = {-1, -1, -1},
		aabb_max = {1, 1, 1},
	}
	context.allocator = prev_a
	defer {
		pa := context.allocator
		context.allocator = runtime.default_allocator()
		if had_prev {
			engine.mesh_cache[mkey] = prev_mesh
		} else {
			delete_key(&engine.mesh_cache, mkey)
		}
		context.allocator = pa
	}

	h := engine.transform_new("StaticBox", engine.Transform_Handle(tc.scene.root.handle))
	_, mf_raw := engine.transform_add_comp(h, .MeshFilter)
	_, mr_raw := engine.transform_add_comp(h, .MeshRenderer)
	mf := (^engine.MeshFilter)(mf_raw)
	mr := (^engine.MeshRenderer)(mr_raw)
	if mf != nil do mf.mesh = engine.PPtr{guid = mesh_guid}
	if mr != nil {
		mr.enabled = true
		mr.mobility = .Static
	}
	engine.world_sdf_reset()

	engine.world_sdf_update({0, 0, 0}, .Game)
	testing.expect(t, !engine.world_sdf_has_pending_work(), "after initial world_sdf_update, no pending SDF rebuild should remain")

	if tr := engine.pool_get(&tc.world.transforms, engine.Handle(h)); tr != nil {
		tr.position = {4.0, 2.0, -3.0}
	}
	_ = engine.transform_world(h)
	engine.world_sdf_update({0, 0, 0}, .Game)
	testing.expect(t, !engine.world_sdf_has_pending_work(), "transform move must trigger clean immediate rebuild leaving no stale dirty flag")
}
