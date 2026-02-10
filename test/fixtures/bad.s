; bad.s - Known-bad assembly (secret-derived memory accesses)
; Should produce violations

.section __TEXT,__text
.globl _unsafe_function
.p2align 2

_unsafe_function:
    ; Stack frame setup
    stp x29, x30, [sp, #-16]!
    mov x29, sp

    ; Load a secret value
    ldr x0, [x20]        ; x0 = secret from memory

    ; BAD: Use secret as base address (cache-timing leak)
    ldr x1, [x0]         ; violation: unknown base x0

    ; BAD: Use secret as index (cache-timing leak)
    ldr x2, [x21, x0]    ; violation: unknown index x0

    ; BAD: Secret-derived address via arithmetic
    add x3, x0, #256     ; x3 = secret + offset
    ldr x4, [x3]         ; violation: unknown base x3

    ; BAD: Secret used in shifted index
    ldr x5, [x21, x0, lsl #3]  ; violation: unknown index x0

    ; Frame teardown
    ldp x29, x30, [sp], #16
    ret
