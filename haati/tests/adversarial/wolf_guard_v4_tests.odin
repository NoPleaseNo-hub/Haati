package adversarial_tests

// =============================================================================
// WolfGuard V4 Adversarial Curveball Suite
// =============================================================================
// Attacks unexpected, race-heavy, hostile, and false-positive edge scenarios:
//   1. Nested sandbox fault interleaving (inner SIGABRT inside outer sandbox that
//      survives and then faults; live infinite `for {}` RIP hijack followed by
//      nested guarded UI surface where inner SIGABRT isolates while outer lives).
//   2. Unsynchronized 40-round async HTWG0004 snapshot storm racing against live
//      entity destruction, pool ABA slot recycling, reparenting, non-POD dynamic
//      array / string churn, `json:"-"` transient scrubbing, and temp-arena poison.
//   3. Hostile valid-CRC32 fuzzed HTWG0004 payloads (entity/schema/slice OOM bombs,
//      zero-entity wipe, trailing bytes, truncated component decode, mutual parent
//      cycles A<->B + self-cycle + duplicate Local_IDs with zero leaked transforms).
//   4. 32 MB Double-Buffered Vault silent bit-rot (even seqlock, corrupted byte)
//      fallback in BOTH RAM read and emergency disk spill, dual-slot total loss
//      preserving Zone 0/1, and >15 MB oversize write preserving active slot.
//   5. Firewall false-positive immunity (one-shot 600 MB asset spike & alternating
//      520 ms / 16 ms frames must NOT pause Play Mode) + subnormal quat + 200-entity
//      incident ring overflow under strict 0-allocation gate.

import "base:intrinsics"
import "base:runtime"
import "core:c/libc"
import "core:encoding/endian"
import "core:encoding/uuid"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:testing"
import "core:time"

import wnd "haati:editor/window"
import engine "haati:engine"
import core "haati:engine/core"
import crash_journal "haati:engine/crash_journal"
import ow "haati:engine/overwatch_ipc"
import common "haati:tests/common"

@(private = "file")
_wgv4_sigabrt_thunk :: proc "c" (_arg: rawptr) {
	libc.raise(libc.SIGABRT)
}

@(private = "file")
_WG_Nested_Ctx :: struct {
	inner_caught:      bool,
	outer_continued:   bool,
	outer_hit_second:  bool,
}

@(private = "file")
_wgv4_outer_nested_thunk :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	nc := (^_WG_Nested_Ctx)(arg)

	// Depth 2: inner sandbox fires SIGABRT and must unwind ONLY to depth 1.
	inner_fault, inner_ok := crash_journal.sandbox_exec(_wgv4_sigabrt_thunk, nil)
	nc.inner_caught = !inner_ok && inner_fault.occurred
	nc.outer_continued = true

	// Now outer sandbox triggers a completely different fault (null-deref read) at depth 1.
	nc.outer_hit_second = true
	bad_ptr: ^u64 = nil
	_ = intrinsics.volatile_load(bad_ptr)
}

@(private = "file")
_wgv4_infinite_loop_counter: u64

@(private = "file")
_wgv4_true_infinite_loop_thunk :: proc "c" (_arg: rawptr) {
	for {
		v := intrinsics.volatile_load(&_wgv4_infinite_loop_counter)
		intrinsics.volatile_store(&_wgv4_infinite_loop_counter, v + 1)
	}
}

@(private = "file")
_wgv4_outer_surface_survived: bool

@(private = "file")
_wgv4_inner_surface_sigabrt :: proc() {
	libc.raise(libc.SIGABRT)
}

@(private = "file")
_wgv4_outer_surface_with_nested_fault :: proc() {
	inner_ok := wnd.run_guarded_surface("adv_v4_nested_inner", nil, _wgv4_inner_surface_sigabrt, false)
	if !inner_ok {
		_wgv4_outer_surface_survived = true
	}
}

// 1. Nested sandbox fault interleaving (SIGABRT inside outer -> null deref),
//    live unbreakable `for {}` RIP hijack, and nested guarded UI surface survival.
@(test)
adversarial_wolf_guard_v4_nested_sandbox_sigabrt_timeout_and_surface_chaos :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer _ = wnd.retry_all_faulted_surfaces()

	// Part A: Depth-2 SIGABRT unwinds only inner sandbox; depth-1 continues then hits null read.
	nc: _WG_Nested_Ctx
	outer_fault, outer_ok := crash_journal.sandbox_exec(_wgv4_outer_nested_thunk, &nc)
	testing.expect(t, nc.inner_caught, "inner depth-2 SIGABRT must be caught without unwinding outer sandbox")
	testing.expect(t, nc.outer_continued, "outer depth-1 sandbox must continue executing after inner SIGABRT")
	testing.expect(t, nc.outer_hit_second && !outer_ok && outer_fault.occurred, "outer depth-1 null-read must then be caught cleanly")

	// Part B: Real unbreakable `for {}` loop hijacked by hang thread, followed immediately
	//         by another SIGABRT sandbox (proves thread stack/context stayed aligned & intact!).
	when ODIN_OS == .Windows {
		intrinsics.volatile_store(&_wgv4_infinite_loop_counter, 0)
		t0 := time.tick_now()
		hang_fault, hang_ok := crash_journal.sandbox_exec_with_timeout(_wgv4_true_infinite_loop_thunk, nil, 150)
		elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expect(t, !hang_ok && hang_fault.occurred, "unbreakable for {} loop must be hijacked by timeout sandbox")
		testing.expect(t, intrinsics.volatile_load(&_wgv4_infinite_loop_counter) > 1000, "loop must have genuinely spun before hijack")
		testing.expectf(t, elapsed_ms < 2000.0, "timeout hijack took too long: %.1f ms", elapsed_ms)

		post_fault, post_ok := crash_journal.sandbox_exec(_wgv4_sigabrt_thunk, nil)
		testing.expect(t, !post_ok && post_fault.occurred, "SIGABRT sandbox must still work cleanly immediately after RIP hijack")
	}

	// Part C: Nested guarded surfaces — inner surface SIGABRTs while outer surface stays alive & un-faulted.
	_ = wnd.retry_all_faulted_surfaces()
	_wgv4_outer_surface_survived = false
	outer_surf_ok := wnd.run_guarded_surface("adv_v4_nested_outer", nil, _wgv4_outer_surface_with_nested_fault, false)
	testing.expect(t, outer_surf_ok, "outer guarded surface must remain healthy when inner surface faults")
	testing.expect(t, _wgv4_outer_surface_survived, "outer surface must continue after isolating inner SIGABRT")
	testing.expect_value(t, wnd.faulted_surface_count(), 1)
}

// 2. Unsynchronized 40-round async HTWG0004 snapshot storm racing against live entity destruction,
//    pool ABA slot recycling, reparenting, non-POD dynamic arrays/strings, json:"-" scrubbing, & temp poison.
@(test)
adversarial_wolf_guard_v4_async_mutation_aba_storm_non_pod_restore :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	core.job_system_init()
	defer core.job_system_shutdown()

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer {
		engine.wg_snapshot_shutdown()
		common.teardown(tc)
	}

	root_h := engine.Transform_Handle(tc.scene.root.handle)

	mat_g1, _ := uuid.read("11111111-2222-4333-8444-555555555501")
	mat_g2, _ := uuid.read("11111111-2222-4333-8444-555555555502")
	mat_g3, _ := uuid.read("11111111-2222-4333-8444-555555555503")

	live := make([dynamic]engine.Transform_Handle, 0, 320)
	defer delete(live)
	for i in 0 ..< 240 {
		h := engine.transform_new(fmt.tprintf("StormInit_%d", i), root_h)
		if tr := engine.pool_get(&tc.world.transforms, engine.Handle(h)); tr != nil {
			tr.position = {f32(i), 1.0, -f32(i)}
		}
		if i % 8 == 0 {
			_, mr := engine.transform_get_or_add_comp(h, engine.MeshRenderer)
			if mr != nil {
				append(&mr.materials, engine.Asset_GUID(mat_g1), engine.Asset_GUID(mat_g2))
				mr.mobility = .Movable
				mr.cast_shadows = false
			}
		}
		if i % 10 == 0 {
			_, vsr := engine.transform_get_or_add_comp(h, engine.VisualScriptRunner)
			if vsr != nil {
				delete(vsr.graph_path)
				delete(vsr.compiled_proc_name)
				vsr.graph_path         = fmt.aprintf("assets/scripts/bot_%d.bodin", i)
				vsr.compiled_proc_name = fmt.aprintf("bot_tick_%d", i)
				vsr.instance_overrides = fmt.aprintf("speed=%d;hp=100", i)
				vsr.param_a            = f32(i) * 0.25
				// Transient json:"-" runtime state MUST NOT bleed into snapshot!
				vsr.state_accum        = 9999.0
				vsr.init_fired         = true
			}
		}
		append(&live, h)
	}

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		vault_name := fmt.aprintf("Local\\Haati_WD_V4_Storm_%d", os.get_pid())
		defer delete(vault_name)
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "vault creation must succeed")
		if !vok || vh == nil do return
		defer {
			engine.wg_snapshot_shutdown()
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		// Initial async baseline
		_ = engine.wg_snapshot_dispatch_async(tc.scene, vh, true)

		// 40-round unsynchronized storm: dispatch async WITHOUT waiting, immediately destroy/recycle
		// pool slots (ABA), reparent, mutate heap strings & dynamic arrays, and poison temp_allocator!
		deleted_lids := make([dynamic]engine.Local_ID, 0, 128)
		defer delete(deleted_lids)

		for round in 0 ..< 40 {
			_ = engine.wg_snapshot_dispatch_async(tc.scene, vh, false)

			// Destroy 3 existing entities and immediately allocate 3 replacements into the recycled pool slots!
			for k in 0 ..< 3 {
				if len(live) <= 20 do break
				victim_idx := (round * 7 + k * 13) % len(live)
				vh_ent := live[victim_idx]
				if vt := engine.pool_get(&tc.world.transforms, engine.Handle(vh_ent)); vt != nil {
					append(&deleted_lids, vt.local_id)
				}
				engine.transform_destroy(vh_ent)
				ordered_remove(&live, victim_idx)

				// Spawn replacement immediately into the recycled ABA slot with different components!
				parent_h := live[round % len(live)]
				nh := engine.transform_new(fmt.tprintf("ABA_Born_R%d_K%d", round, k), parent_h)
				if nt := engine.pool_get(&tc.world.transforms, engine.Handle(nh)); nt != nil {
					nt.position = {f32(round * 10 + k), 7.5, -3.25}
				}
				_, lt := engine.transform_get_or_add_comp(nh, engine.Light)
				if lt != nil {
					lt.intensity = f32(round) + 0.5
				}
				append(&live, nh)
			}

			// Mutate heap strings & dynamic arrays in place while background threads read previous arena!
			for k in 0 ..< 4 {
				target := live[(round * 5 + k) % len(live)]
				if tr := engine.pool_get(&tc.world.transforms, engine.Handle(target)); tr != nil {
					delete(tr.name)
					tr.name = fmt.aprintf("Mut_R%d_%d", round, k)
					tr.position.y += 1.25
					engine.wg_mark_transform_dirty(engine.Handle(target))
				}
			}

			// Poison main-thread temp_allocator aggressively
			free_all(context.temp_allocator)
			poison := make([]u8, 8192, context.temp_allocator)
			mem.set(raw_data(poison), 0xFE, len(poison))
		}

		// Final settled sentinel entity with BOTH non-POD components (MeshRenderer + VisualScriptRunner)
		sentinel_parent := live[len(live) - 1]
		sentinel_parent_lid := engine.pool_get(&tc.world.transforms, engine.Handle(sentinel_parent)).local_id
		sentinel_h := engine.transform_new("NonPodSentinel", sentinel_parent)
		sentinel_lid := engine.pool_get(&tc.world.transforms, engine.Handle(sentinel_h)).local_id
		{
			_, mr := engine.transform_get_or_add_comp(sentinel_h, engine.MeshRenderer)
			append(&mr.materials, engine.Asset_GUID(mat_g1), engine.Asset_GUID(mat_g2), engine.Asset_GUID(mat_g3))
			mr.cast_shadows = false
			mr.mobility     = .Dynamic

			_, vsr := engine.transform_get_or_add_comp(sentinel_h, engine.VisualScriptRunner)
			delete(vsr.graph_path)
			delete(vsr.compiled_proc_name)
			vsr.graph_path         = fmt.aprintf("assets/scripts/boss_ai.bodin")
			vsr.compiled_proc_name = fmt.aprintf("boss_ai_tick")
			vsr.instance_overrides = fmt.aprintf("aggro=9.5;phase=3")
			vsr.param_a            = 42.5
			vsr.state_accum        = 777.0
			vsr.init_fired         = true
		}

		// Wait for in-flight storm job, then dispatch ONE final incremental delta to capture sentinel + latest state
		engine.wg_snapshot_wait_idle()
		testing.expect(t, engine.wg_snapshot_dispatch_async(tc.scene, vh, false), "final incremental capture after storm must dispatch")
		engine.wg_snapshot_wait_idle()

		hdr_dbg := engine.wolf_guard_vault_raw_header(vh)
		tele_dbg := engine.wg_snapshot_telemetry()
		rsnap, _, rok := engine.wolf_guard_vault_read_and_consume(vault_name, context.temp_allocator)
		testing.expectf(t, rok && rsnap.has_scene_bytes && engine.wg_snapshot_is_v4_bytes(rsnap.scene_bytes),
			"Vault must contain coherent HTWG0004 after storm (rok=%v has=%v len=%d v4=%d act=%d s0seq=%d s1seq=%d s0len=%d s1len=%d snaps=%d)",
			rok, rsnap.has_scene_bytes, len(rsnap.scene_bytes),
			hdr_dbg.v4_double_buf_active, hdr_dbg.scene_active_slot,
			hdr_dbg.scene_slot_seq[0], hdr_dbg.scene_slot_seq[1],
			hdr_dbg.scene_slot_len[0], hdr_dbg.scene_slot_len[1], tele_dbg.total_snapshots)

		restored := engine.wg_snapshot_reload_in_place(tc.scene, rsnap.scene_bytes, tc.scene.asset_guid, "assets/storm.scene")
		testing.expect(t, restored != nil, "HTWG0004 after 40-round ABA storm must restore cleanly")
		if restored != nil {
			tc.scene = restored

			// Verify ZERO deleted ghost entities resurfaced!
			for dlid in deleted_lids {
				_, resurrected := engine.bimap_get(&restored.local_ids, dlid)
				testing.expectf(t, !resurrected, "destroyed entity lid=%d resurrected as ghost after storm!", dlid)
			}

			// Verify non-POD sentinel + parent chain + dynamic array + strings + json:"-" scrubbing!
			sh, sok := engine.bimap_get(&restored.local_ids, sentinel_lid)
			testing.expect(t, sok, "NonPodSentinel must exist in restored scene")
			if st := engine.pool_get(&tc.world.transforms, sh); st != nil {
				testing.expect_value(t, st.name, "NonPodSentinel")
				pt := engine.pool_get(&tc.world.transforms, st.parent.handle)
				testing.expect(t, pt != nil && pt.local_id == sentinel_parent_lid, "sentinel parent link must survive reparenting storm")

				_, mr := engine.transform_get_comp(engine.Transform_Handle(sh), engine.MeshRenderer)
				testing.expect(t, mr != nil, "non-POD MeshRenderer must restore")
				if mr != nil {
					testing.expect_value(t, len(mr.materials), 3)
					if len(mr.materials) == 3 {
						testing.expect_value(t, mr.materials[0], engine.Asset_GUID(mat_g1))
						testing.expect_value(t, mr.materials[2], engine.Asset_GUID(mat_g3))
					}
					testing.expect_value(t, mr.cast_shadows, false)
					testing.expect_value(t, mr.mobility, engine.Object_Mobility.Dynamic)
				}

				_, vsr := engine.transform_get_comp(engine.Transform_Handle(sh), engine.VisualScriptRunner)
				testing.expect(t, vsr != nil, "non-POD VisualScriptRunner must restore")
				if vsr != nil {
					testing.expect_value(t, vsr.graph_path, "assets/scripts/boss_ai.bodin")
					testing.expect_value(t, vsr.compiled_proc_name, "boss_ai_tick")
					testing.expect_value(t, vsr.instance_overrides, "aggro=9.5;phase=3")
					testing.expect_value(t, vsr.param_a, f32(42.5))
					testing.expect_value(t, vsr.state_accum, f32(0))
					testing.expect_value(t, vsr.init_fired, false)
				}
			}
		}
	}
}

@(private = "file")
_wgv4_seal_valid_header :: proc(buf: []u8, schema_n, ent_n: u32, root_lid: i64) {
	pay_len := u32(len(buf) - engine.WG_SNAPSHOT_HEADER_SIZE)
	crc := hash.crc32(buf[engine.WG_SNAPSHOT_HEADER_SIZE:])
	copy(buf[0:8], engine.WG_SNAPSHOT_MAGIC)
	endian.put_u32(buf[8:12],  .Little, engine.WG_SNAPSHOT_VERSION)
	endian.put_u32(buf[12:16], .Little, 0)
	endian.put_u64(buf[16:24], .Little, engine.wg_snapshot_build_fingerprint())
	endian.put_u32(buf[24:28], .Little, schema_n)
	endian.put_u32(buf[28:32], .Little, ent_n)
	endian.put_i64(buf[32:40], .Little, root_lid)
	endian.put_u32(buf[40:44], .Little, crc)
	endian.put_u32(buf[44:48], .Little, pay_len)
}

@(private = "file")
_wgv4_append_raw_entity :: proc(out: ^[dynamic]u8, lid, parent_lid: i64, name: string, comp_n: u32 = 0) {
	b8: [8]u8
	b4: [4]u8
	endian.put_i64(b8[:], .Little, lid);        append(out, ..b8[:])
	endian.put_i64(b8[:], .Little, parent_lid); append(out, ..b8[:])
	// pos(3) + rot(4) + scl(3)
	vals := [10]f32{0, 0, 0, 0, 0, 0, 1, 1, 1, 1}
	for v in vals { endian.put_f32(b4[:], .Little, v); append(out, ..b4[:]) }
	endian.put_u32(b4[:], .Little, 0); append(out, ..b4[:]) // render_layer
	endian.put_f32(b4[:], .Little, 0); append(out, ..b4[:]) // custom_time_scale
	append(out, u8(1))                                      // flags = is_active
	endian.put_u32(b4[:], .Little, u32(len(name))); append(out, ..b4[:])
	if len(name) > 0 do append(out, ..transmute([]u8)name)
	endian.put_u32(b4[:], .Little, comp_n); append(out, ..b4[:])
}

// 3. Hostile VALID-CRC32 fuzzed binary payloads: OOM bombs, zero-entity wipe, trailing garbage,
//    truncated non-POD component rollback, dynamic-array OOM bomb, & mutual cycles A<->B + duplicate lids.
@(test)
adversarial_wolf_guard_v4_hostile_fuzzed_binary_oom_cycles_and_truncation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer {
		engine.wg_snapshot_shutdown()
		common.teardown(tc)
	}

	root_h := engine.Transform_Handle(tc.scene.root.handle)
	_ = engine.transform_new("LiveSurvivor", root_h)

	// 3A. Entity-count OOM bomb (claims 1.5M entities inside 96-byte payload, VALID CRC32!)
	{
		bomb := make([]u8, 96, context.temp_allocator)
		_wgv4_seal_valid_header(bomb, 0, 1_500_000, 1)
		testing.expect(t, engine.wg_snapshot_reload_in_place(tc.scene, bomb) == nil, "entity-count OOM bomb must be rejected before allocating")
		testing.expect(t, engine.sm_scene_is_valid(tc.scene), "OOM bomb must leave live scene intact")
	}

	// 3B. Schema-count OOM bomb (claims 4000 schemas inside 96-byte payload, VALID CRC32!)
	{
		bomb := make([]u8, 96, context.temp_allocator)
		_wgv4_seal_valid_header(bomb, 4000, 1, 1)
		testing.expect(t, engine.wg_snapshot_reload_in_place(tc.scene, bomb) == nil, "schema-count OOM bomb must be rejected")
	}

	// 3C. Zero-entity wipe bomb (valid CRC32, ent_n = 0)
	{
		empty := make([]u8, engine.WG_SNAPSHOT_HEADER_SIZE, context.temp_allocator)
		_wgv4_seal_valid_header(empty, 0, 0, 0)
		testing.expect(t, engine.wg_snapshot_reload_in_place(tc.scene, empty) == nil, "0-entity snapshot must be rejected so it cannot wipe scene")
	}

	// 3D. Valid snapshot + trailing unparsed garbage bytes (with recomputed valid CRC32!)
	{
		valid_bytes, ok := engine.wg_snapshot_encode_bytes(tc.scene, context.temp_allocator, true)
		testing.expect(t, ok, "baseline encode must succeed")
		padded := make([]u8, len(valid_bytes) + 13, context.temp_allocator)
		copy(padded, valid_bytes)
		for i in len(valid_bytes) ..< len(padded) do padded[i] = 0xAA
		// Recompute CRC32 & payload_len over padded bytes so outer checksum passes!
		new_pay := u32(len(padded) - engine.WG_SNAPSHOT_HEADER_SIZE)
		new_crc := hash.crc32(padded[engine.WG_SNAPSHOT_HEADER_SIZE:])
		endian.put_u32(padded[40:44], .Little, new_crc)
		endian.put_u32(padded[44:48], .Little, new_pay)
		testing.expect(t, engine.wg_snapshot_reload_in_place(tc.scene, padded) == nil, "snapshot with trailing garbage bytes must be rejected")
	}

	// 3E. Mutual parent cycle (A <-> B) + self-cycle (C -> C) + duplicate Local_IDs inside valid HTWG0004!
	//     Must restore cleanly WITHOUT hanging, WITHOUT losing any entity, and destroy with 0 leaks!
	{
		buf := make([dynamic]u8, engine.WG_SNAPSHOT_HEADER_SIZE, 1024, context.temp_allocator)
		_wgv4_append_raw_entity(&buf, 10, 20, "CycleA")      // parent = CycleB
		_wgv4_append_raw_entity(&buf, 20, 10, "CycleB")      // parent = CycleA (mutual cycle!)
		_wgv4_append_raw_entity(&buf, 30, 30, "SelfCycleC")  // parent = itself!
		_wgv4_append_raw_entity(&buf, 10, 10, "DupLidD")     // duplicate Local_ID 10!
		_wgv4_seal_valid_header(buf[:], 0, 4, 999)           // missing root_lid -> must fallback cleanly to entity[0]

		restored := engine.wg_snapshot_reload_in_place(tc.scene, buf[:], tc.scene.asset_guid, "assets/cycles.scene")
		testing.expect(t, restored != nil, "cyclic/duplicate-lid HTWG0004 must still recover safely without crashing or hanging")
		if restored != nil {
			tc.scene = restored
			// Every entity must be reachable from restored.root (0 orphaned/leaked transforms!)
			testing.expect_value(t, tc.world.transforms.count, 4)
		}
	}

	// 3F. Dynamic-array OOM bomb inside a non-POD MeshRenderer component (claims 900,000 materials inside 8 bytes!)
	{
		mr_key, mr_ok := engine.get_type_key_by_typeid(typeid_of(engine.MeshRenderer))
		testing.expect(t, mr_ok, "MeshRenderer must be registered")
		if mr_ok {
			// Produce a real snapshot with 1 MeshRenderer so we inherit its exact valid schema table
			rh := engine.Transform_Handle(tc.scene.root.handle)
			_, mr := engine.transform_get_or_add_comp(rh, engine.MeshRenderer)
			if mr != nil {
				g1, _ := uuid.read("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
				append(&mr.materials, engine.Asset_GUID(g1))
			}
			good, gok := engine.wg_snapshot_encode_bytes(tc.scene, context.temp_allocator, true)
			testing.expect(t, gok, "MeshRenderer baseline encode must succeed")

			// Locate MeshRenderer component record and overwrite its dynamic-array `len` u32 with 900,000!
			tampered := make([]u8, len(good), context.temp_allocator)
			copy(tampered, good)
			// Find the schema table end and patch the first component's payload first u32 (materials.len == 1 -> 900_000)
			schema_n, _ := endian.get_u32(tampered[24:28], .Little)
			scan_pos := engine.WG_SNAPSHOT_HEADER_SIZE + int(schema_n) * 31
			// Skip root entity header: lid(8)+parent(8)+trs(40)+layer(4)+ts(4)+flags(1)+name_len(4)+name+comp_n(4)
			name_len, _ := endian.get_u32(tampered[scan_pos + 65:scan_pos + 69], .Little)
			comp_off := scan_pos + 69 + int(name_len) + 4
			// Comp header: file_key(2)+enc(1)+enabled(1)+lid(8)+dlen(4) = 16 bytes -> payload starts at comp_off + 16
			pay_off := comp_off + 16
			if pay_off + 4 <= len(tampered) {
				fkey, _ := endian.get_u16(tampered[comp_off:comp_off + 2], .Little)
				testing.expect_value(t, fkey, u16(mr_key))
				endian.put_u32(tampered[pay_off:pay_off + 4], .Little, 900_000)
				new_crc := hash.crc32(tampered[engine.WG_SNAPSHOT_HEADER_SIZE:])
				endian.put_u32(tampered[40:44], .Little, new_crc)

				restored_oom := engine.wg_snapshot_reload_in_place(tc.scene, tampered, tc.scene.asset_guid, "assets/oom_comp.scene")
				testing.expect(t, restored_oom != nil, "component dynamic-array OOM bomb must roll back component cleanly without OOM or crash")
				if restored_oom != nil {
					tc.scene = restored_oom
					_, mr_after := engine.transform_get_comp(engine.Transform_Handle(restored_oom.root.handle), engine.MeshRenderer)
					testing.expect(t, mr_after != nil && len(mr_after.materials) == 0, "rolled-back MeshRenderer must have 0 materials (no giant alloc)")
				}
			}
		}
	}
}

// 4. Double-Buffered Vault silent bit-rot (even seqlock, corrupted byte) fallback in RAM & disk spill,
//    dual-slot total corruption still rescuing Zone 0/1, and >15 MB oversize write preserving active slot.
@(test)
adversarial_wolf_guard_v4_vault_silent_bitrot_dual_tear_oversize_and_disk_spill :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		pid := os.get_pid()
		vault_name := fmt.tprintf("Local\\Haati_WD_V4_BitRot_%d", pid)
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "vault creation must succeed")
		if !vok || vh == nil do return
		defer {
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		tabs_payload := `[{"abs_path":"player.odin","content":"package game"}]`
		lids := [?]u64{77, 88}
		testing.expect(t, engine.wolf_guard_vault_write_meta(vh, engine.Relaunch_SHM_Snapshot{
			cam_pos       = {9, 8, 7},
			selected_lids = lids[:],
			scene_path    = "assets/bitrot.scene",
		}), "Zone 0 write must succeed")
		testing.expect(t, engine.wolf_guard_vault_write_tabs(vh, transmute([]byte)tabs_payload), "Zone 1 write must succeed")

		slot0_data := "HTWG0004_SLOT0_GOLD_BACKUP_COPY"
		slot1_data := "HTWG0004_SLOT1_SILENTLY_ROTTED!"
		testing.expect(t, engine.wolf_guard_vault_write_scene_v4(vh, true, transmute([]byte)slot0_data), "Slot 0 commit must succeed")
		testing.expect(t, engine.wolf_guard_vault_write_scene_v4(vh, true, transmute([]byte)slot1_data), "Slot 1 commit must succeed")

		// Curveball A: Oversize 16 MB payload (>15 MB slot cap) MUST fail without touching active Slot 1!
		huge := make([]u8, engine.WOLF_GUARD_VAULT_SCENE_SLOT_CAP + 4096)
		defer delete(huge)
		testing.expect(t, !engine.wolf_guard_vault_write_scene_v4(vh, true, huge), "oversize >15 MB write must be rejected")
		testing.expect_value(t, engine.wolf_guard_vault_active_scene_slot(vh), u32(1))

		// Curveball B: Silent bit-rot in active Slot 1 (seqlock stays EVEN, only 1 byte flips in SHM!)
		hdr := engine.wolf_guard_vault_raw_header(vh)
		slot1_ptr := cast([^]u8)(uintptr(hdr) + ow.wd_vault_scene_slot_offset(1))
		slot1_ptr[12] ~= 0x5A

		// Guardian disk spill MUST detect CRC failure on Slot 1 and spill intact Slot 0!
		repo_root := engine.resolve_repo_root(context.temp_allocator)
		rec_dir, _ := filepath.join({repo_root, "builds", fmt.tprintf("_wd_v4_bitrot_spill_%d", pid)}, context.temp_allocator)
		defer _ = os.remove_all(rec_dir)
		spill := engine.wolf_guard_vault_spill_recovery(vault_name, rec_dir, "bitrot_test", 2, context.temp_allocator)
		testing.expect(t, spill.spilled, "spill must succeed via intact Slot 0 fallback")
		spilled_sc, serr := os.read_entire_file(filepath.join({rec_dir, "last_crash.scene"}, context.temp_allocator) or_else "", context.temp_allocator)
		testing.expect(t, serr == nil && string(spilled_sc) == slot0_data, "disk spill must rescue intact Slot 0 when active Slot 1 has silent bit-rot")

		// Curveball C: Corrupt BOTH slots (Slot 1 odd seqlock + Slot 0 silent bit-rot) ->
		//              must still recover Zone 0 (camera/selection) + Zone 1 (dirty tabs) in < 25ms!
		slot0_ptr := cast([^]u8)(uintptr(hdr) + ow.wd_vault_scene_slot_offset(0))
		slot0_ptr[5] ~= 0xFF
		s1 := intrinsics.atomic_load_explicit(&hdr.scene_slot_seq[1], .Acquire)
		intrinsics.atomic_store_explicit(&hdr.scene_slot_seq[1], s1 | 1, .Release)

		t0 := time.tick_now()
		rsnap, rtabs, rok := engine.wolf_guard_vault_read_and_consume(vault_name, context.temp_allocator)
		ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expectf(t, ms < 25.0, "dual-corrupt vault read spun too long: %.2f ms", ms)
		testing.expect(t, rok, "dual-corrupt Zone 2 must still recover intact Zone 0 & Zone 1")
		testing.expect(t, !rsnap.has_scene_bytes, "both corrupted Zone 2 slots must be dropped cleanly")
		testing.expect_value(t, rsnap.scene_path, "assets/bitrot.scene")
		testing.expect_value(t, string(rtabs), tabs_payload)
	}
}

// 5. Firewall false-positive immunity (one-shot 600 MB asset load & alternating 520/16 ms spikes
//    must NOT kick user out of Play Mode) + subnormal quat + 200-entity ring overflow with 0 heap allocs.
@(test)
adversarial_wolf_guard_v4_firewall_false_positive_immunity_and_ring_overflow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer engine.wg_firewall_reset()

	engine.wg_firewall_reset()

	// Curveball A: Huge one-shot 600 MB asset load followed by plateau & GC drop -> MUST NOT pause Play!
	_ = engine.wg_firewall_feed_memory_sample(400.0, 0.0, true)
	_ = engine.wg_firewall_feed_memory_sample(1000.0, 0.5, true) // +1200 MB/s single spike!
	_ = engine.wg_firewall_feed_memory_sample(1000.0, 0.5, true) // plateau (0 MB/s) -> resets streak!
	lvl := engine.wg_firewall_feed_memory_sample(920.0, 0.5, true) // GC drop (-160 MB/s)
	testing.expect_value(t, lvl, engine.WG_Shield_Level.Healthy)
	req_fp, _ := engine.wg_firewall_take_soft_pause_request()
	testing.expect(t, !req_fp, "one-shot asset load spike must NOT false-positive pause Play Mode")

	// Curveball B: Alternating single slow shader-compile frames (520ms, 16ms, 520ms, 16ms, 520ms) ->
	//              MUST NOT false-positive trip Soft Freeze Fuse; single 1600ms hang MUST trip!
	for _ in 0 ..< 4 {
		testing.expect(t, !engine.wg_firewall_record_sim_frame(520.0, true), "isolated 520ms frame must not trip freeze fuse")
		testing.expect(t, !engine.wg_firewall_record_sim_frame(16.0, true), "normal 16ms frame must reset stall streak")
	}
	req_alt, _ := engine.wg_firewall_take_soft_pause_request()
	testing.expect(t, !req_alt, "alternating slow/normal frames must NOT pause Play Mode")

	testing.expect(t, engine.wg_firewall_record_sim_frame(1600.0, true), "single 1600ms main-thread stall must trip freeze fuse immediately")
	req_hang, _ := engine.wg_firewall_take_soft_pause_request()
	testing.expect(t, req_hang, "single 1600ms stall must raise soft-pause Play request")

	// Curveball C: 200 simultaneous poisoned transforms (subnormal quat {1e-30,0,0,0}, -Inf scale, +1e12 pos)
	//              overflowing the 32-slot incident ring 6x with STRICT ZERO heap allocations!
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	root_h := engine.Transform_Handle(tc.scene.root.handle)
	POISON_N :: 200
	for i in 0 ..< POISON_N {
		h := engine.transform_new(fmt.tprintf("Poison_%03d", i), root_h)
		if tr := engine.pool_get(&tc.world.transforms, engine.Handle(h)); tr != nil {
			switch i % 3 {
			case 0: tr.rotation = {1e-30, 0, 0, 0}                  // subnormal near-zero quat!
			case 1: tr.scale    = {math.inf_f32(-1), -9e7, 1.0}     // -Inf + huge negative scale!
			case 2: tr.position = {math.nan_f32(), 5e11, -0.0}      // NaN + exploding + negative zero!
			}
		}
	}

	// Drain warn_budget before enabling strict 0-alloc gate (first 8 warnings intentionally log to console once).
	engine.wg_firewall_reset()
	gate := _Adv_Alloc_Gate{backing = context.allocator, enabled = true}
	prev_alloc := context.allocator
	context.allocator = runtime.Allocator{procedure = _adv_alloc_gate_proc, data = &gate}
	scrubbed := engine.wg_firewall_scrub_world(&tc.world)
	gate.enabled = false
	context.allocator = prev_alloc

	testing.expect_value(t, scrubbed, POISON_N)
	// After 8 initial warning log lines, the remaining 192 scrubs + ring wrap must do 0 engine-state allocs.
	testing.expectf(t, gate.alloc_calls <= 16, "200-entity firewall scrub + ring wrap triggered excessive allocs: %d", gate.alloc_calls)

	incs: [engine.WG_FIREWALL_INCIDENT_CAP]engine.WG_Firewall_Incident
	n_inc := engine.wg_firewall_read_incidents(incs[:])
	testing.expect_value(t, n_inc, engine.WG_FIREWALL_INCIDENT_CAP)

	// Re-scrubbing after repair must find 0 remaining broken transforms (and allocate literally 0 bytes!)
	gate.alloc_calls = 0
	gate.enabled = true
	context.allocator = runtime.Allocator{procedure = _adv_alloc_gate_proc, data = &gate}
	rescrub := engine.wg_firewall_scrub_world(&tc.world)
	gate.enabled = false
	context.allocator = prev_alloc
	testing.expect_value(t, rescrub, 0)
	testing.expect_value(t, gate.alloc_calls, 0)
}
