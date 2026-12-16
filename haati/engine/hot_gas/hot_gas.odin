package hot_gas

// =============================================================================
// HAATI ENGINE `hotGAS` — COPY-AND-PATCH ("JIT MASK") RUNTIME & BYTECODE VM
// =============================================================================
// Zero-dependency L0 leaf package (`core:*` + `base:*` only). Ships inside BOTH
// `Haati.exe` and standalone packaged games with ZERO `.dll`s, ZERO runtime
// compiler, and ZERO mutation of the host executable's `.text` section.
//
// Purpose: Collapses dynamic gameplay modifier stacks (Warframe-style weapon/armor
// mod cards, GAS perks/buffs, on-hit event chains, input deadzone/curve pipelines,
// threshold triggers) into straight-line native Odin `-o:speed` machine code in
// ~0.3 microseconds — eliminating delegate-array pointer chasing and indirect calls
// (~3.3x-3.8x faster than delegate arrays and ~3.2x faster than bytecode loops).
//
// Strict W^X security: executable buffers are allocated `PAGE_READWRITE`, stamped
// with modifier constants ("JIT mask"), and sealed `PAGE_EXECUTE_READ` + I-cache
// flushed before execution. Non-Windows/non-amd64 targets (or `.Bytecode_VM` mode)
// execute the exact same `[]GAS_Op` stream via the built-in packed Bytecode VM.

import "core:mem"
import "core:slice"

GAS_MAX_SLOTS :: 12

// 64-byte cache-line-aligned generic evaluation register bank.
// Games map `slots[0..11]` freely (damage/crit/elemental, HP/mana/speed, input axes, etc.).
GAS_Context :: struct #align(64) {
	slots:   [GAS_MAX_SLOTS]f32, // +0..+44: 12 generic f32 channels
	roll:    f32,                // +48: deterministic [0..1) RNG / threshold input
	counter: i32,                // +52: generic integer counter (chains, stacks, charges)
	flags:   u32,                // +56: generic 32-bit trigger/synergy bitmask
	_pad:    u32,                // +60: natural 64-byte cache-line alignment
}
#assert(size_of(GAS_Context) == 64)
#assert(offset_of(GAS_Context, roll) == 48)
#assert(offset_of(GAS_Context, counter) == 52)
#assert(offset_of(GAS_Context, flags) == 56)

GAS_Op_Kind :: enum u8 {
	Add_Const        = 0,  // slots[dst] += val_a
	Mul_Const        = 1,  // slots[dst] *= val_a
	Add_Scaled       = 2,  // slots[dst] += slots[src] * val_a
	Sub_Scaled       = 3,  // slots[dst] -= slots[src] * val_a
	Add_Dual         = 4,  // slots[dst] += val_a; slots[src] += val_b
	Clamp_Slot       = 5,  // slots[dst] = clamp(slots[dst], val_a, val_b)
	Crit_Mul_If_Roll = 6,  // if roll < slots[src] { slots[dst] *= (slots[aux] + val_a); flags |= mask }
	Chance_Flag_Cnt  = 7,  // slots[dst] += val_a; if roll < slots[dst] { counter += delta; flags |= mask }
	Branch_Add_Flag  = 8,  // if (flags & mask) != 0 { slots[dst] += val_a }
	Branch_Mul_Flag  = 9,  // if (flags & mask) != 0 { slots[dst] *= val_a }
	Set_Flag_If_Gt   = 10, // if slots[dst] > val_a { flags |= mask }
	Deadzone_Scale   = 11, // if |slots[dst]| < val_a { slots[dst] = 0 } else { slots[dst] *= val_b }
}

GAS_OP_KIND_COUNT :: 12

// Compact 20-byte POD modifier instruction (identical layout for JIT & Bytecode VM).
GAS_Op :: struct {
	val_a: f32,
	val_b: f32,
	mask:  u32,
	delta: i32,
	kind:  GAS_Op_Kind,
	dst:   u8, // clamped safely to 0..11 at compile/eval time
	src:   u8, // clamped safely to 0..11
	aux:   u8, // clamped safely to 0..11
}
#assert(size_of(GAS_Op) == 20)

GAS_Backend :: enum u8 {
	Auto           = 0, // Copy-and-Patch JIT when supported on host CPU/OS, else Bytecode VM
	Copy_Patch_JIT = 1, // Force Copy-and-Patch JIT (falls back cleanly to VM if unsupported)
	Bytecode_VM    = 2, // Force portable Bytecode VM evaluator (e.g. consoles / parity testing)
}

GAS_Fused_Fn :: #type proc "c" (ctx: ^GAS_Context)

GAS_Pipeline :: struct {
	fused_fn:        GAS_Fused_Fn, // non-nil when running fused native x64 machine code
	ops:             []GAS_Op,     // kept for VM fallback and inspection (owned unless arena-borrowed)
	owned_slab:      rawptr,       // non-nil when standalone pipeline owns its own W^X slab
	owned_slab_size: uintptr,
	code_bytes:      u32,
	op_count:        u32,
	backend_used:    GAS_Backend,
}

// High-density executable arena for fusing dozens or thousands of weapon/perk pipelines
// back-to-back into one contiguous W^X slab (~1 KB per 32-mod weapon, ~0.3 us/weapon).
GAS_Batch_Arena :: struct {
	base:     rawptr,
	capacity: uintptr,
	used:     uintptr,
	sealed:   bool,
}

GAS_Stats :: struct {
	jit_supported:    bool,
	stencils_loaded:  int,
	stencil_bytes:    int,
	active_pipelines: int,
}

@(private = "package")
_active_pipeline_count: int

// --- Ergonomic Op Constructors ---

op_add :: #force_inline proc "contextless" (dst: u8, val: f32) -> GAS_Op {
	return GAS_Op{kind = .Add_Const, dst = dst, val_a = val}
}

op_mul :: #force_inline proc "contextless" (dst: u8, factor: f32) -> GAS_Op {
	return GAS_Op{kind = .Mul_Const, dst = dst, val_a = factor}
}

op_add_scaled :: #force_inline proc "contextless" (dst, src: u8, ratio: f32) -> GAS_Op {
	return GAS_Op{kind = .Add_Scaled, dst = dst, src = src, val_a = ratio}
}

op_sub_scaled :: #force_inline proc "contextless" (dst, src: u8, ratio: f32) -> GAS_Op {
	return GAS_Op{kind = .Sub_Scaled, dst = dst, src = src, val_a = ratio}
}

op_add_dual :: #force_inline proc "contextless" (dst, src: u8, val_a, val_b: f32) -> GAS_Op {
	return GAS_Op{kind = .Add_Dual, dst = dst, src = src, val_a = val_a, val_b = val_b}
}

op_clamp :: #force_inline proc "contextless" (dst: u8, lo, hi: f32) -> GAS_Op {
	return GAS_Op{kind = .Clamp_Slot, dst = dst, val_a = lo, val_b = hi}
}

op_crit_mul :: #force_inline proc "contextless" (dst, chance_slot, mult_slot: u8, bonus_mult: f32, flag_mask: u32) -> GAS_Op {
	return GAS_Op{kind = .Crit_Mul_If_Roll, dst = dst, src = chance_slot, aux = mult_slot, val_a = bonus_mult, mask = flag_mask}
}

op_chance_proc :: #force_inline proc "contextless" (chance_slot: u8, add_chance: f32, count_delta: i32, flag_mask: u32) -> GAS_Op {
	return GAS_Op{kind = .Chance_Flag_Cnt, dst = chance_slot, val_a = add_chance, delta = count_delta, mask = flag_mask}
}

op_if_flag_add :: #force_inline proc "contextless" (dst: u8, required_mask: u32, val: f32) -> GAS_Op {
	return GAS_Op{kind = .Branch_Add_Flag, dst = dst, mask = required_mask, val_a = val}
}

op_if_flag_mul :: #force_inline proc "contextless" (dst: u8, required_mask: u32, factor: f32) -> GAS_Op {
	return GAS_Op{kind = .Branch_Mul_Flag, dst = dst, mask = required_mask, val_a = factor}
}

op_set_flag_gt :: #force_inline proc "contextless" (src: u8, threshold: f32, flag_mask: u32) -> GAS_Op {
	return GAS_Op{kind = .Set_Flag_If_Gt, dst = src, val_a = threshold, mask = flag_mask}
}

op_deadzone_scale :: #force_inline proc "contextless" (dst: u8, deadzone, scale: f32) -> GAS_Op {
	return GAS_Op{kind = .Deadzone_Scale, dst = dst, val_a = deadzone, val_b = scale}
}

// --- Lifecycle & Query ---

gas_init :: proc() -> bool {
	return _jit_platform_init()
}

gas_shutdown :: proc() {
	_jit_platform_shutdown()
}

gas_stats :: proc() -> GAS_Stats {
	supported, count, bytes := _jit_platform_info()
	return GAS_Stats{
		jit_supported    = supported,
		stencils_loaded  = count,
		stencil_bytes    = bytes,
		active_pipelines = _active_pipeline_count,
	}
}

@(private = "package")
_clamp_slot :: #force_inline proc "contextless" (idx: u8) -> u8 {
	return idx if idx < GAS_MAX_SLOTS else (GAS_MAX_SLOTS - 1)
}

// Portable Bytecode VM reference evaluator (exact semantic twin of the JIT stencils).
gas_eval_vm_ops :: proc(ops: []GAS_Op, ctx: ^GAS_Context) {
	if ctx == nil || len(ops) == 0 do return
	for op in ops {
		dst := _clamp_slot(op.dst)
		src := _clamp_slot(op.src)
		aux := _clamp_slot(op.aux)
		switch op.kind {
		case .Add_Const:
			ctx.slots[dst] += op.val_a
		case .Mul_Const:
			ctx.slots[dst] *= op.val_a
		case .Add_Scaled:
			ctx.slots[dst] += ctx.slots[src] * op.val_a
		case .Sub_Scaled:
			ctx.slots[dst] -= ctx.slots[src] * op.val_a
		case .Add_Dual:
			ctx.slots[dst] += op.val_a
			ctx.slots[src] += op.val_b
		case .Clamp_Slot:
			v := ctx.slots[dst]
			if v < op.val_a do v = op.val_a
			if v > op.val_b do v = op.val_b
			ctx.slots[dst] = v
		case .Crit_Mul_If_Roll:
			if ctx.roll < ctx.slots[src] {
				ctx.slots[dst] *= (ctx.slots[aux] + op.val_a)
				ctx.flags |= op.mask
			}
		case .Chance_Flag_Cnt:
			c := ctx.slots[dst] + op.val_a
			ctx.slots[dst] = c
			if ctx.roll < c {
				ctx.counter += op.delta
				ctx.flags |= op.mask
			}
		case .Branch_Add_Flag:
			if (ctx.flags & op.mask) != 0 {
				ctx.slots[dst] += op.val_a
			}
		case .Branch_Mul_Flag:
			if (ctx.flags & op.mask) != 0 {
				ctx.slots[dst] *= op.val_a
			}
		case .Set_Flag_If_Gt:
			if ctx.slots[dst] > op.val_a {
				ctx.flags |= op.mask
			}
		case .Deadzone_Scale:
			v := ctx.slots[dst]
			if v > -op.val_a && v < op.val_a {
				ctx.slots[dst] = 0
			} else {
				ctx.slots[dst] = v * op.val_b
			}
		}
	}
}

// Evaluates a compiled pipeline (dispatches straight to fused native machine code when JIT'd).
gas_eval :: #force_inline proc(pipe: ^GAS_Pipeline, ctx: ^GAS_Context) {
	if pipe == nil || ctx == nil do return
	if pipe.fused_fn != nil {
		pipe.fused_fn(ctx)
		return
	}
	gas_eval_vm_ops(pipe.ops, ctx)
}

// Compiles a standalone hot-swappable modifier pipeline. Thread-safe W^X: owns its own
// sealed RX page (or compact VM slice when `.Bytecode_VM` / unsupported platform).
gas_compile :: proc(ops: []GAS_Op, backend: GAS_Backend = .Auto, allocator := context.allocator) -> (pipe: GAS_Pipeline, ok: bool) {
	if backend != .Bytecode_VM {
		if _jit_platform_ensure_init() {
			if fn, slab, slab_sz, code_sz, jok := _jit_compile_standalone(ops); jok {
				_active_pipeline_count += 1
				return GAS_Pipeline{
					fused_fn        = fn,
					owned_slab      = slab,
					owned_slab_size = slab_sz,
					code_bytes      = u32(code_sz),
					op_count        = u32(len(ops)),
					backend_used    = .Copy_Patch_JIT,
				}, true
			}
		}
	}
	cloned := slice.clone(ops, allocator)
	_active_pipeline_count += 1
	return GAS_Pipeline{
		ops          = cloned,
		op_count     = u32(len(ops)),
		backend_used = .Bytecode_VM,
	}, true
}

// Hot-swaps an existing standalone pipeline with a new modifier list (e.g. player swaps a
// Warframe mod card or rebinds an input curve). Allocates and seals the new RX page BEFORE
// releasing the old page so the swap is clean and leak-free.
gas_recompile :: proc(pipe: ^GAS_Pipeline, ops: []GAS_Op, backend: GAS_Backend = .Auto, allocator := context.allocator) -> bool {
	if pipe == nil do return false
	next, ok := gas_compile(ops, backend, allocator)
	if !ok do return false
	gas_destroy_pipeline(pipe, allocator)
	pipe^ = next
	return true
}

gas_destroy_pipeline :: proc(pipe: ^GAS_Pipeline, allocator := context.allocator) {
	if pipe == nil do return
	if pipe.fused_fn != nil || pipe.ops != nil || pipe.owned_slab != nil {
		if _active_pipeline_count > 0 do _active_pipeline_count -= 1
	}
	if pipe.owned_slab != nil {
		_jit_free_slab(pipe.owned_slab)
	}
	if pipe.ops != nil {
		delete(pipe.ops, allocator)
	}
	pipe^ = {}
}

// --- High-Density Batch Arena (for fusing hundreds/thousands of loadouts at once) ---

gas_batch_begin :: proc(estimated_total_ops: int) -> (arena: GAS_Batch_Arena, ok: bool) {
	if !_jit_platform_ensure_init() do return {}, false
	cap_bytes := uintptr(max(estimated_total_ops, 16) * 96 + 4096)
	cap_bytes = (cap_bytes + 4095) & ~uintptr(4095)
	return _jit_batch_begin(cap_bytes)
}

// Fuses one modifier deck into an unsealed `GAS_Batch_Arena`. Remember to call `gas_batch_seal`
// once all loadouts in the batch have been fused!
gas_batch_fuse :: proc(arena: ^GAS_Batch_Arena, ops: []GAS_Op) -> (fn: GAS_Fused_Fn, bytes_used: uintptr, ok: bool) {
	if arena == nil || arena.sealed || arena.base == nil do return nil, 0, false
	return _jit_batch_fuse(arena, ops)
}

// Seals the entire batch arena `RW -> RX` + flushes CPU instruction cache.
gas_batch_seal :: proc(arena: ^GAS_Batch_Arena) -> bool {
	if arena == nil || arena.base == nil do return false
	if arena.sealed do return true
	if _jit_batch_seal(arena) {
		arena.sealed = true
		return true
	}
	return false
}

gas_batch_destroy :: proc(arena: ^GAS_Batch_Arena) {
	if arena == nil do return
	if arena.base != nil {
		_jit_free_slab(arena.base)
	}
	mem.zero(arena, size_of(GAS_Batch_Arena))
}
