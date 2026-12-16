package tests

import "core:math"
import "core:testing"
import "haati:engine"

@(private = "file")
_gas_ctx_equal :: proc(a, b: engine.GAS_Context, eps: f32 = 1e-4) -> bool {
	for i in 0 ..< engine.GAS_MAX_SLOTS {
		if math.abs(a.slots[i] - b.slots[i]) > eps do return false
	}
	return a.counter == b.counter && a.flags == b.flags
}

@(test)
test_hot_gas_all_12_ops_jit_vs_vm_parity :: proc(t: ^testing.T) {
	defer engine.gas_shutdown()

	// Exercises every single one of the 12 generic hotGAS opcodes (including negative
	// Sub_Scaled, branchless Clamp, branchless Deadzone_Scale, conditional Crit & Chance,
	// flag-gated synergy perks, and threshold flags).
	ops := [?]engine.GAS_Op{
		engine.gas_op_add(0, 25.0),                            // slot[0] += 25
		engine.gas_op_mul(0, 1.65),                            // slot[0] *= 1.65 (Serration-style)
		engine.gas_op_add_scaled(3, 0, 0.90),                  // slot[3] (Heat) += slot[0] * 0.90
		engine.gas_op_sub_scaled(0, 4, 0.25),                  // slot[0] -= slot[4] * 0.25 (armor mitigation)
		engine.gas_op_add_dual(1, 2, 0.30, 1.20),              // slot[1] (CritChance) += 0.30; slot[2] (CritMult) += 1.20
		engine.gas_op_clamp(1, 0.0, 0.95),                     // clamp CritChance to [0, 0.95]
		engine.gas_op_crit_mul(0, 1, 2, 0.50, 1 << 0),         // if roll < slot[1] { slot[0] *= (slot[2]+0.5); flags |= 1 }
		engine.gas_op_chance_proc(5, 0.40, 3, 1 << 1),         // slot[5] += 0.40; if roll < slot[5] { counter += 3; flags |= 2 }
		engine.gas_op_if_flag_add(0, 1 << 0, 50.0),            // synergy: if Crit -> +50 dmg
		engine.gas_op_if_flag_mul(3, 1 << 1, 1.50),            // synergy: if Status -> 1.5x Heat
		engine.gas_op_set_flag_gt(0, 300.0, 1 << 2),           // threshold: if dmg > 300 -> Overkill flag
		engine.gas_op_deadzone_scale(6, 0.15, 2.0),            // input axis inside deadzone -> 0
		engine.gas_op_deadzone_scale(7, 0.15, 2.0),            // input axis outside deadzone -> *2.0
		engine.gas_op_deadzone_scale(8, 0.15, 2.0),            // negative input outside deadzone -> *2.0
	}

	pipe_jit, ok_j := engine.gas_compile(ops[:], .Copy_Patch_JIT)
	testing.expect(t, ok_j, "gas_compile(JIT) should succeed")
	defer engine.gas_destroy_pipeline(&pipe_jit)

	pipe_vm, ok_v := engine.gas_compile(ops[:], .Bytecode_VM)
	testing.expect(t, ok_v, "gas_compile(VM) should succeed")
	defer engine.gas_destroy_pipeline(&pipe_vm)

	when ODIN_OS == .Windows && ODIN_ARCH == .amd64 {
		testing.expect_value(t, pipe_jit.backend_used, engine.GAS_Backend.Copy_Patch_JIT)
		testing.expect(t, pipe_jit.fused_fn != nil, "Win64 hotGAS must produce native fused function pointer")
		st := engine.gas_stats()
		testing.expect(t, st.jit_supported && st.stencils_loaded == engine.GAS_OP_KIND_COUNT, "all 12 stencils must load")
	}

	// Test across both triggering (roll=0.10) and non-triggering (roll=0.99) RNG paths!
	for roll in ([3]f32{0.05, 0.45, 0.99}) {
		base := engine.GAS_Context{
			slots = {100.0, 0.25, 2.0, 10.0, 20.0, 0.15, 0.08, 0.50, -0.60, 0, 0, 0},
			roll  = roll,
		}
		c_jit := base
		c_vm  := base
		engine.gas_eval(&pipe_jit, &c_jit)
		engine.gas_eval(&pipe_vm, &c_vm)

		testing.expect(t, _gas_ctx_equal(c_jit, c_vm), "JIT and VM must produce identical results across all 12 ops")
		testing.expect_value(t, c_jit.slots[6], f32(0.0))
		testing.expect(t, math.abs(c_jit.slots[7] - 1.0) < 1e-4, "positive axis outside deadzone should scale by 2.0")
		testing.expect(t, math.abs(c_jit.slots[8] - (-1.2)) < 1e-4, "negative axis outside deadzone should scale by 2.0")
	}
}

@(test)
test_hot_gas_dynamic_recompile_and_bounds_safety :: proc(t: ^testing.T) {
	defer engine.gas_shutdown()

	// Empty pipeline must be a safe no-op.
	empty_pipe, ok_e := engine.gas_compile(nil, .Auto)
	testing.expect(t, ok_e, "empty pipeline compile should succeed")
	defer engine.gas_destroy_pipeline(&empty_pipe)
	c_empty := engine.GAS_Context{slots = {42.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}}
	engine.gas_eval(&empty_pipe, &c_empty)
	testing.expect_value(t, c_empty.slots[0], f32(42.0))

	// Hot-recompile a live weapon loadout + verify out-of-bounds slot clamping (dst=255 -> slot 11).
	v1 := [2]engine.GAS_Op{
		engine.gas_op_add(0, 10.0),
		engine.gas_op_add(255, 7.0), // out-of-bounds -> safely clamped to slot 11
	}
	pipe, ok := engine.gas_compile(v1[:], .Auto)
	testing.expect(t, ok, "initial compile failed")
	defer engine.gas_destroy_pipeline(&pipe)

	ctx1 := engine.GAS_Context{slots = {100.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1.0}}
	engine.gas_eval(&pipe, &ctx1)
	testing.expect(t, math.abs(ctx1.slots[0] - 110.0) < 1e-4, "v1 slot[0] expected 110")
	testing.expect(t, math.abs(ctx1.slots[11] - 8.0) < 1e-4, "clamped slot[11] expected 8")

	// Swap equipped mod cards in place!
	v2 := [2]engine.GAS_Op{
		engine.gas_op_mul(0, 3.0),
		engine.gas_op_add(0, 5.0),
	}
	testing.expect(t, engine.gas_recompile(&pipe, v2[:], .Auto), "gas_recompile should succeed")
	ctx2 := engine.GAS_Context{slots = {100.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}}
	engine.gas_eval(&pipe, &ctx2)
	testing.expect(t, math.abs(ctx2.slots[0] - 305.0) < 1e-4, "v2 recompiled slot[0] expected 305")
}

@(test)
test_hot_gas_batch_arena_256_loadouts_parity :: proc(t: ^testing.T) {
	defer engine.gas_shutdown()

	when ODIN_OS == .Windows && ODIN_ARCH == .amd64 {
		N_LOADOUTS :: 256
		OPS_PER    :: 16
		arena, aok := engine.gas_batch_begin(N_LOADOUTS * OPS_PER)
		testing.expect(t, aok, "gas_batch_begin should succeed on Win64")
		defer engine.gas_batch_destroy(&arena)

		decks := make([][OPS_PER]engine.GAS_Op, N_LOADOUTS)
		defer delete(decks)
		fns := make([]engine.GAS_Fused_Fn, N_LOADOUTS)
		defer delete(fns)

		seed := u32(0xCAFE_BABE)
		next_u32 :: proc(s: ^u32) -> u32 {
			x := s^
			x ~= x << 13
			x ~= x >> 17
			x ~= x << 5
			s^ = x
			return x
		}

		for i in 0 ..< N_LOADOUTS {
			for m in 0 ..< OPS_PER {
				k := engine.GAS_Op_Kind(next_u32(&seed) % engine.GAS_OP_KIND_COUNT)
				dst := u8(next_u32(&seed) % 8)
				src := u8(next_u32(&seed) % 8)
				aux := u8(next_u32(&seed) % 8)
				va := 0.1 + f32(next_u32(&seed) % 100) * 0.02
				vb := 0.5 + f32(next_u32(&seed) % 100) * 0.03
				if k == .Clamp_Slot && va > vb {
					va, vb = vb, va
				}
				decks[i][m] = engine.GAS_Op{
					kind  = k,
					dst   = dst,
					src   = src,
					aux   = aux,
					val_a = va,
					val_b = vb,
					mask  = u32(1) << (next_u32(&seed) % 8),
					delta = i32(1 + (next_u32(&seed) % 5)),
				}
			}
			fn, _, fok := engine.gas_batch_fuse(&arena, decks[i][:])
			testing.expect(t, fok && fn != nil, "gas_batch_fuse should succeed")
			fns[i] = fn
		}
		testing.expect(t, engine.gas_batch_seal(&arena), "gas_batch_seal(RW->RX) should succeed")

		for i in 0 ..< N_LOADOUTS {
			base := engine.GAS_Context{
				slots = {50.0, 0.3, 1.8, 12.0, 8.0, 0.25, 0.4, -0.5, 1.0, 2.0, 3.0, 4.0},
				roll  = f32(i % 100) * 0.01,
			}
			c_jit := base
			c_vm  := base
			fns[i](&c_jit)
			engine.gas_eval_vm_ops(decks[i][:], &c_vm)
			testing.expect(t, _gas_ctx_equal(c_jit, c_vm, 1e-2), "batch arena fused loadout must match Bytecode VM")
		}
	}
}
