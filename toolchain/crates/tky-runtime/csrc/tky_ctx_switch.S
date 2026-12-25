#ifdef __APPLE__
#define SYM(name) _##name
#else
#define SYM(name) name
#endif

.text

#if defined(__aarch64__) || defined(_M_ARM64)

.globl SYM(tky_ctx_switch)
.p2align 2
SYM(tky_ctx_switch):
    /* Save callee-saved GP registers into from (x0) */
    stp x19, x20, [x0, #0]
    stp x21, x22, [x0, #16]
    stp x23, x24, [x0, #32]
    stp x25, x26, [x0, #48]
    stp x27, x28, [x0, #64]
    stp x29, x30, [x0, #80]
    mov x9, sp
    str x9, [x0, #96]
    /* Save callee-saved FP/SIMD registers d8..d15 */
    stp d8,  d9,  [x0, #104]
    stp d10, d11, [x0, #120]
    stp d12, d13, [x0, #136]
    stp d14, d15, [x0, #152]

    /* Restore callee-saved GP registers from to (x1) */
    ldp x19, x20, [x1, #0]
    ldp x21, x22, [x1, #16]
    ldp x23, x24, [x1, #32]
    ldp x25, x26, [x1, #48]
    ldp x27, x28, [x1, #64]
    ldp x29, x30, [x1, #80]
    ldr x9, [x1, #96]
    mov sp, x9
    /* Restore callee-saved FP/SIMD registers d8..d15 */
    ldp d8,  d9,  [x1, #104]
    ldp d10, d11, [x1, #120]
    ldp d12, d13, [x1, #136]
    ldp d14, d15, [x1, #152]

    ret

.globl SYM(tky_fiber_trampoline)
.p2align 2
SYM(tky_fiber_trampoline):
    /* x19 holds TkyFiber* set up during fiber initialization */
    mov x0, x19
    bl SYM(tky_fiber_entry)
    brk #0

#elif defined(__x86_64__) || defined(_M_X64)

.globl SYM(tky_ctx_switch)
.p2align 4
SYM(tky_ctx_switch):
    /* Save callee-saved registers into from (%rdi) */
    movq %rbx, 0(%rdi)
    movq %rbp, 8(%rdi)
    movq %r12, 16(%rdi)
    movq %r13, 24(%rdi)
    movq %r14, 32(%rdi)
    movq %r15, 40(%rdi)
    movq (%rsp), %rax
    movq %rax, 56(%rdi)
    leaq 8(%rsp), %rax
    movq %rax, 48(%rdi)

    /* Restore callee-saved registers from to (%rsi) */
    movq 0(%rsi), %rbx
    movq 8(%rsi), %rbp
    movq 16(%rsi), %r12
    movq 24(%rsi), %r13
    movq 32(%rsi), %r14
    movq 40(%rsi), %r15
    movq 48(%rsi), %rsp
    jmp *56(%rsi)

.globl SYM(tky_fiber_trampoline)
.p2align 4
SYM(tky_fiber_trampoline):
    /* %r12 holds TkyFiber* */
    movq %r12, %rdi
    call SYM(tky_fiber_entry)
    ud2

#else
#error "Unsupported architecture for Tsukuyomi stackful fiber context switching"
#endif
