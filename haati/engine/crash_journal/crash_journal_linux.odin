#+build linux
package crash_journal

// Extracts the faulting instruction pointer (`RIP` on x86_64, `PC` + `LR` on arm64)
// directly from the Linux kernel's `ucontext_t` frame so crash logs and sandbox
// unwinds capture the exact faulting function instead of starting inside the handler.

@(private)
_crash_fault_pc :: proc "contextless" (ctx: rawptr) -> (pc: rawptr, lr: rawptr) {
	if ctx == nil do return nil, nil
	base := uintptr(ctx)
	when ODIN_ARCH == .amd64 {
		// SysV Linux x86_64 `ucontext_t`: `uc_mcontext.gregs` starts at offset 40; `REG_RIP == 16` -> offset 168.
		rip := (^uintptr)(base + 168)^
		return rawptr(rip), nil
	} else when ODIN_ARCH == .arm64 {
		// Linux aarch64 `ucontext_t`: `uc_mcontext` (`sigcontext`) starts at offset 176:
		// `fault_address` (176), `regs[0..30]` (184..432; `regs[30]` LR = 424), `sp` (432), `pc` (440).
		arm_lr := (^uintptr)(base + 424)^
		arm_pc := (^uintptr)(base + 440)^
		return rawptr(arm_pc), rawptr(arm_lr)
	} else {
		_ = base
		return nil, nil
	}
}
