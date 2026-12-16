#+build !windows, !amd64
package hot_gas

// Portable fallback stub for non-Win64 targets (macOS, Linux/SteamOS, ARM64, consoles).
// All `hot_gas` pipelines transparently run on the identical packed Bytecode VM evaluator.

@(private = "package")
_jit_platform_init :: proc() -> bool {
	return false
}

@(private = "package")
_jit_platform_ensure_init :: proc() -> bool {
	return false
}

@(private = "package")
_jit_platform_shutdown :: proc() {}

@(private = "package")
_jit_platform_info :: proc() -> (supported: bool, count: int, bytes: int) {
	return false, 0, 0
}

@(private = "package")
_jit_compile_standalone :: proc(ops: []GAS_Op) -> (fn: GAS_Fused_Fn, slab: rawptr, slab_size: uintptr, code_bytes: uintptr, ok: bool) {
	_ = ops
	return nil, nil, 0, 0, false
}

@(private = "package")
_jit_batch_begin :: proc(cap_bytes: uintptr) -> (arena: GAS_Batch_Arena, ok: bool) {
	_ = cap_bytes
	return {}, false
}

@(private = "package")
_jit_batch_fuse :: proc(arena: ^GAS_Batch_Arena, ops: []GAS_Op) -> (fn: GAS_Fused_Fn, bytes_used: uintptr, ok: bool) {
	_ = arena
	_ = ops
	return nil, 0, false
}

@(private = "package")
_jit_batch_seal :: proc(arena: ^GAS_Batch_Arena) -> bool {
	_ = arena
	return false
}

@(private = "package")
_jit_free_slab :: proc(slab: rawptr) {
	_ = slab
}
