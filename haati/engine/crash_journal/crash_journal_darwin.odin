#+build darwin
package crash_journal

import "core:c"
import darwin "core:sys/darwin"

// The trap frame breaks the frame-pointer chain, so libc backtrace inside a
// handler cannot see the faulting function — its walk starts at the handler.
// The real PC/LR live in the signal's ucontext, so read them and prepend.
// Minimal darwin layout: only the mcontext pointer's position matters.
@(private = "file")
_Ucontext :: struct {
	onstack:  c.int,
	sigmask:  u32,
	ss_sp:    rawptr,
	ss_size:  c.size_t,
	ss_flags: c.int,
	link:     rawptr,
	mcsize:   c.size_t,
	mcontext: rawptr,
}

// _STRUCT_MCONTEXT64 on Apple Silicon (arm64): exception state first, then thread state.
@(private = "file")
_Mcontext_Arm64 :: struct #packed {
	es_far: u64,
	es_esr: u32,
	es_exc: u32,
	thread: darwin.arm_thread_state64_t,
}

// _STRUCT_MCONTEXT64 on Intel macOS (x86_64): 16-byte exception state + 16 GPRs before `rip`.
@(private = "file")
_Mcontext_Amd64 :: struct #packed {
	es_trapno:     u16,
	es_cpu:        u16,
	es_err:        u32,
	es_faultvaddr: u64,
	gprs:          [16]u64, // rax, rbx, rcx, rdx, rdi, rsi, rbp, rsp, r8..r15
	rip:           u64,
}

@(private)
_crash_fault_pc :: proc "contextless" (ctx: rawptr) -> (pc: rawptr, lr: rawptr) {
	if ctx == nil do return nil, nil
	uc := (^_Ucontext)(ctx)
	if uc.mcontext == nil do return nil, nil
	when ODIN_ARCH == .arm64 {
		mc := (^_Mcontext_Arm64)(uc.mcontext)
		return rawptr(uintptr(mc.thread.pc)), rawptr(uintptr(mc.thread.lr))
	} else when ODIN_ARCH == .amd64 {
		mc := (^_Mcontext_Amd64)(uc.mcontext)
		return rawptr(uintptr(mc.rip)), nil
	} else {
		return nil, nil
	}
}
