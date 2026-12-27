const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");

const is_wasm = builtin.target.cpu.arch.isWasm();
const entry_sym = if (builtin.target.os.tag == .macos) "_tky_fiber_entry" else "tky_fiber_entry";

/// Low-level callee-saved context switch between two TkyCpuCtx buffers.
/// Register layout matches csrc/tky_ctx_switch.S byte-for-byte:
/// - aarch64: x19..x30 @ 0..88, sp @ 96, d8..d15 @ 104..160 (168 bytes total).
/// - x86_64: rbx @ 0, rbp @ 8, r12..r15 @ 16..40, rsp @ 48, rip @ 56 (64 bytes total).
/// Marked noinline and exported with ThinLTO retention via fiber.zig anchor.
pub const tky_ctx_switch_impl = if (is_wasm) struct {} else struct {
    pub noinline fn tky_ctx_switch(from: *abi.TkyCpuCtx, to: *const abi.TkyCpuCtx) callconv(.naked) void {
        _ = from;
        _ = to;
        switch (builtin.target.cpu.arch) {
            .aarch64 => asm volatile (
                \\stp x19, x20, [x0, #0]
                \\stp x21, x22, [x0, #16]
                \\stp x23, x24, [x0, #32]
                \\stp x25, x26, [x0, #48]
                \\stp x27, x28, [x0, #64]
                \\stp x29, x30, [x0, #80]
                \\mov x9, sp
                \\str x9, [x0, #96]
                \\stp d8,  d9,  [x0, #104]
                \\stp d10, d11, [x0, #120]
                \\stp d12, d13, [x0, #136]
                \\stp d14, d15, [x0, #152]
                \\ldp x19, x20, [x1, #0]
                \\ldp x21, x22, [x1, #16]
                \\ldp x23, x24, [x1, #32]
                \\ldp x25, x26, [x1, #48]
                \\ldp x27, x28, [x1, #64]
                \\ldp x29, x30, [x1, #80]
                \\ldr x9, [x1, #96]
                \\mov sp, x9
                \\ldp d8,  d9,  [x1, #104]
                \\ldp d10, d11, [x1, #120]
                \\ldp d12, d13, [x1, #136]
                \\ldp d14, d15, [x1, #152]
                \\ret
            ),
            .x86_64 => asm volatile (
                \\movq %rbx, 0(%rdi)
                \\movq %rbp, 8(%rdi)
                \\movq %r12, 16(%rdi)
                \\movq %r13, 24(%rdi)
                \\movq %r14, 32(%rdi)
                \\movq %r15, 40(%rdi)
                \\movq (%rsp), %rax
                \\movq %rax, 56(%rdi)
                \\leaq 8(%rsp), %rax
                \\movq %rax, 48(%rdi)
                \\movq 0(%rsi), %rbx
                \\movq 8(%rsi), %rbp
                \\movq 16(%rsi), %r12
                \\movq 24(%rsi), %r13
                \\movq 32(%rsi), %r14
                \\movq 40(%rsi), %r15
                \\movq 48(%rsi), %rsp
                \\jmp *56(%rsi)
            ),
            else => @compileError("Unsupported architecture for Tsukuyomi stackful fiber context switching"),
        }
    }

    /// Initial entry trampoline jumped/returned to when a new fiber starts.
    /// Expects the TkyFiber* pointer in x19 (aarch64) or %r12 (x86_64).
    pub noinline fn tky_fiber_trampoline() callconv(.naked) void {
        switch (builtin.target.cpu.arch) {
            .aarch64 => asm volatile ("mov x0, x19\nbl " ++ entry_sym ++ "\nbrk #0\n"),
            .x86_64 => asm volatile ("movq %r12, %rdi\ncall " ++ entry_sym ++ "\nud2\n"),
            else => @compileError("Unsupported architecture for Tsukuyomi stackful fiber context switching"),
        }
    }
};

comptime {
    if (!is_wasm) {
        @export(&tky_ctx_switch_impl.tky_ctx_switch, .{ .name = "tky_ctx_switch" });
        @export(&tky_ctx_switch_impl.tky_fiber_trampoline, .{ .name = "tky_fiber_trampoline" });
    }
    std.debug.assert(@sizeOf(abi.TkyCpuCtx) == 176);
}
