; good.s - Known-good assembly (stack/heap accesses only)
; Should produce no violations

.section __TEXT,__text
.globl _safe_function
.p2align 2

_safe_function:
    ; Stack frame setup
    stp x29, x30, [sp, #-16]!
    mov x29, sp

    ; Load from GHC stack pointer (x20)
    ldr x0, [x20, #8]
    ldr x1, [x20, #16]

    ; Store to GHC heap pointer (x21)
    str x0, [x21]
    str x1, [x21, #8]

    ; Load from hardware stack
    ldr x2, [sp, #24]

    ; PC-relative constant pool
    adrp x8, _constant@PAGE
    add x8, x8, _constant@PAGEOFF
    ldr x3, [x8]

    ; Store pair to stack
    stp x0, x1, [sp, #-32]!

    ; Load pair from stack
    ldp x4, x5, [sp], #32

    ; Frame teardown
    ldp x29, x30, [sp], #16
    ret
