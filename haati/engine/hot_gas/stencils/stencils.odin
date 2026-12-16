package hot_gas_stencils

// =============================================================================
// HAATI ENGINE `hotGAS` COPY-AND-PATCH STENCILS (`stencils.odin`)
// =============================================================================
// Compiled ONCE at build time with `odin build -no-entry-point -build-mode:obj -o:speed`
// into `compiled/stencils_windows_amd64.obj` and embedded via `#load` inside the engine
// and standalone games (zero .dlls, zero runtime compiler, zero .exe mutation).
//
// Each leaf stencil operates on a 64-byte cache-line-aligned `GAS_Context` passed in RCX
// (Win64 C ABI). Unique 32-bit byte-offset sentinels (`HOLE_OFF_*`) and bitmask/float
// sentinels (`HOLE_F32_*`, `HOLE_U32_*`) are automatically located in the COFF .obj and
// stamped at equip/rebind time ("JIT Mask") in ~0.3 microseconds!

// Generic 64-byte cache-line-aligned register bank (matches `hot_gas.GAS_Context` 1:1).
GAS_Context :: struct #align(64) {
	slots:   [12]f32, // +0..+44: 12 generic f32 channels (damage, crit, speed, input axis, etc.)
	roll:    f32,     // +48: deterministic [0..1) RNG / threshold input
	counter: i32,     // +52: generic integer counter (chains, stacks, bounces, charges)
	flags:   u32,     // +56: generic 32-bit trigger/synergy bitmask
	_pad:    u32,     // +60: natural 64-byte alignment
}
#assert(size_of(GAS_Context) == 64)
#assert(offset_of(GAS_Context, roll) == 48)
#assert(offset_of(GAS_Context, counter) == 52)
#assert(offset_of(GAS_Context, flags) == 56)

// Unique 32-bit sentinel displacements (never collide with real x64 opcodes or valid slot offsets 0..44).
// All are positive 4-byte-aligned signed 32-bit offsets so LLVM emits `[rcx + disp32]` directly!
HOLE_OFF_A :: uintptr(0x1122_3340) // dst slot byte offset (patched to dst * 4 in 0..44)
HOLE_OFF_B :: uintptr(0x1122_4450) // src slot byte offset (patched to src * 4 in 0..44)
HOLE_OFF_C :: uintptr(0x1122_5560) // 3rd slot byte offset (patched to aux * 4 in 0..44)

// Unique float/u32 constant sentinels patched into each pipeline's adjacent .rdata pool or imm32.
HOLE_F32_A_BITS :: u32(0x3F12_3456)
HOLE_F32_B_BITS :: u32(0x4023_4567)
HOLE_U32_MASK   :: u32(0x2468_ACE0)
HOLE_I32_DELTA  :: i32(0x1357_2460)

@(private = "file")
_slot_ptr :: #force_inline proc "contextless" (ctx: ^GAS_Context, off: uintptr) -> ^f32 {
	return (^f32)(uintptr(ctx) + off)
}

// 0. Add_Const: slots[dst] += val_a
@(export)
gas_stencil_add_const :: proc "c" (ctx: ^GAS_Context) {
	p := _slot_ptr(ctx, HOLE_OFF_A)
	p^ += transmute(f32)u32(HOLE_F32_A_BITS)
}

// 1. Mul_Const: slots[dst] *= val_a
@(export)
gas_stencil_mul_const :: proc "c" (ctx: ^GAS_Context) {
	p := _slot_ptr(ctx, HOLE_OFF_A)
	p^ *= transmute(f32)u32(HOLE_F32_A_BITS)
}

// 2. Add_Scaled: slots[dst] += slots[src] * val_a
@(export)
gas_stencil_add_scaled :: proc "c" (ctx: ^GAS_Context) {
	dst := _slot_ptr(ctx, HOLE_OFF_A)
	src := _slot_ptr(ctx, HOLE_OFF_B)
	dst^ += src^ * transmute(f32)u32(HOLE_F32_A_BITS)
}

// 3. Sub_Scaled: slots[dst] -= slots[src] * val_a
@(export)
gas_stencil_sub_scaled :: proc "c" (ctx: ^GAS_Context) {
	dst := _slot_ptr(ctx, HOLE_OFF_A)
	src := _slot_ptr(ctx, HOLE_OFF_B)
	dst^ -= src^ * transmute(f32)u32(HOLE_F32_A_BITS)
}

// 4. Add_Dual: slots[dst] += val_a; slots[src] += val_b
@(export)
gas_stencil_add_dual :: proc "c" (ctx: ^GAS_Context) {
	a := _slot_ptr(ctx, HOLE_OFF_A)
	b := _slot_ptr(ctx, HOLE_OFF_B)
	a^ += transmute(f32)u32(HOLE_F32_A_BITS)
	b^ += transmute(f32)u32(HOLE_F32_B_BITS)
}

// 5. Clamp_Slot: slots[dst] = clamp(slots[dst], val_a, val_b)
@(export)
gas_stencil_clamp :: proc "c" (ctx: ^GAS_Context) {
	p := _slot_ptr(ctx, HOLE_OFF_A)
	v := p^
	lo := transmute(f32)u32(HOLE_F32_A_BITS)
	hi := transmute(f32)u32(HOLE_F32_B_BITS)
	if v < lo do v = lo
	if v > hi do v = hi
	p^ = v
}

// 6. Crit_Mul_If_Roll_Lt: if roll < slots[src] { slots[dst] *= (slots[aux] + val_a); flags |= mask }
@(export)
gas_stencil_crit_mul_if_roll :: proc "c" (ctx: ^GAS_Context) {
	chance := _slot_ptr(ctx, HOLE_OFF_B)^
	if ctx.roll < chance {
		dst := _slot_ptr(ctx, HOLE_OFF_A)
		mult := _slot_ptr(ctx, HOLE_OFF_C)^
		dst^ *= (mult + transmute(f32)u32(HOLE_F32_A_BITS))
		ctx.flags |= HOLE_U32_MASK
	}
}

// 7. Chance_Flag_Count: slots[dst] += val_a; if roll < slots[dst] { counter += delta; flags |= mask }
@(export)
gas_stencil_chance_flag_count :: proc "c" (ctx: ^GAS_Context) {
	chance_p := _slot_ptr(ctx, HOLE_OFF_A)
	c := chance_p^ + transmute(f32)u32(HOLE_F32_A_BITS)
	chance_p^ = c
	if ctx.roll < c {
		ctx.counter += HOLE_I32_DELTA
		ctx.flags |= HOLE_U32_MASK
	}
}

// 8. Branch_Add_If_Flag: if (flags & mask) != 0 { slots[dst] += val_a }
@(export)
gas_stencil_branch_add_flag :: proc "c" (ctx: ^GAS_Context) {
	if (ctx.flags & HOLE_U32_MASK) != 0 {
		p := _slot_ptr(ctx, HOLE_OFF_A)
		p^ += transmute(f32)u32(HOLE_F32_A_BITS)
	}
}

// 9. Branch_Mul_If_Flag: if (flags & mask) != 0 { slots[dst] *= val_a }
@(export)
gas_stencil_branch_mul_flag :: proc "c" (ctx: ^GAS_Context) {
	if (ctx.flags & HOLE_U32_MASK) != 0 {
		p := _slot_ptr(ctx, HOLE_OFF_A)
		p^ *= transmute(f32)u32(HOLE_F32_A_BITS)
	}
}

// 10. Set_Flag_If_Gt: if slots[dst] > val_a { flags |= mask }
@(export)
gas_stencil_set_flag_if_gt :: proc "c" (ctx: ^GAS_Context) {
	v := _slot_ptr(ctx, HOLE_OFF_A)^
	if v > transmute(f32)u32(HOLE_F32_A_BITS) {
		ctx.flags |= HOLE_U32_MASK
	}
}

// 11. Deadzone_Scale: if slots[dst] > -val_a && slots[dst] < val_a { slots[dst] = 0 } else { slots[dst] *= val_b }
@(export)
gas_stencil_deadzone_scale :: proc "c" (ctx: ^GAS_Context) {
	p := _slot_ptr(ctx, HOLE_OFF_A)
	v := p^
	dz := transmute(f32)u32(HOLE_F32_A_BITS)
	if v > -dz && v < dz {
		p^ = 0
	} else {
		p^ = v * transmute(f32)u32(HOLE_F32_B_BITS)
	}
}
