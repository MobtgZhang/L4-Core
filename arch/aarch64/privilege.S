.text
.balign 2048
.global a64_vectors
.macro vector target
    b \target
    .space 124
.endm
a64_vectors:
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_sync
    vector a64_irq
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
    vector a64_fatal
.macro save
    sub sp, sp, #272
    stp x0, x1, [sp, #0]
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x19, [sp, #144]
    stp x20, x21, [sp, #160]
    stp x22, x23, [sp, #176]
    stp x24, x25, [sp, #192]
    stp x26, x27, [sp, #208]
    stp x28, x29, [sp, #224]
    str x30, [sp, #240]
    mrs x9, sp_el0
    str x9, [sp, #248]
    mrs x9, elr_el1
    str x9, [sp, #256]
    mrs x9, spsr_el1
    str x9, [sp, #264]
.endm
a64_sync:
    save
    mov x0, sp
    mov x1, #0
    mrs x2, esr_el1
    mrs x3, far_el1
    bl a64_dispatch
    mov sp, x0
    b a64_restore
a64_irq:
    save
    mov x0, sp
    mov x1, #1
    mov x2, #0
    mov x3, #0
    bl a64_dispatch
    mov sp, x0
    b a64_restore
a64_fatal:
    mrs x0, esr_el1
    mrs x1, elr_el1
    mrs x2, far_el1
    bl a64_exception
1:  wfi
    b 1b
.global a64_switch
a64_switch:
    msr ttbr0_el1, x0
    dsb ish
    tlbi vmalle1
    dsb ish
    isb
    ret
.global a64_sync_executable
a64_sync_executable:
    mrs x2, ctr_el0
    ubfx x2, x2, #16, #4
    mov x3, #4
    lsl x3, x3, x2
    add x1, x0, x1
    sub x2, x3, #1
    bic x0, x0, x2
1:  dc cvau, x0
    add x0, x0, x3
    cmp x0, x1
    b.lo 1b
    dsb ish
    ic iallu
    dsb ish
    isb
    ret
.global finish_on_stack
finish_on_stack:
    mov sp, x0
    bl kernel_users_finished
    b arch_halt
.global a64_timer
a64_timer:
    mrs x0, cntfrq_el0
    mov x1, #100
    udiv x0, x0, x1
    msr cntp_tval_el0, x0
    mov x0, #1
    msr cntp_ctl_el0, x0
    isb
    ret
.global a64_level
a64_level:
    mrs x0, CurrentEL
    ret
.global a64_enter
a64_enter:
    // x0 = new TTBR0; x1 = saved frame. Clean firmware's data cache before MMU replacement.
    mov x19, x0
    mov x20, x1
    mrs x10, clidr_el1
    mov x11, #0
1:  add x12, x11, x11, lsl #1
    lsr x12, x10, x12
    and x12, x12, #7
    cmp x12, #2
    b.lt 5f
    lsl x12, x11, #1
    msr csselr_el1, x12
    isb
    mrs x13, ccsidr_el1
    and x14, x13, #7
    add x14, x14, #4
    ubfx x15, x13, #3, #10
    clz w16, w15
    ubfx x17, x13, #13, #15
2:  mov x18, x15
3:  lsl x0, x18, x16
    lsl x1, x17, x14
    orr x0, x0, x1
    orr x0, x0, x12
    dc cisw, x0
    subs x18, x18, #1
    b.ge 3b
    subs x17, x17, #1
    b.ge 2b
5:  add x11, x11, #1
    cmp x11, #7
    b.lt 1b
    dsb sy
    mrs x9, sctlr_el1
    bic x9, x9, #1
    bic x9, x9, #4
    bic x9, x9, #0x1000
    msr sctlr_el1, x9
    isb
    mov x0, #0xff
    msr mair_el1, x0
    ldr x0, =0x200803510
    msr tcr_el1, x0
    msr ttbr0_el1, x19
    msr ttbr1_el1, xzr
    adr x0, a64_vectors
    msr vbar_el1, x0
    tlbi vmalle1
    dsb sy
    isb
    bic x9, x9, #0x80000
    orr x9, x9, #1
    orr x9, x9, #4
    orr x9, x9, #0x1000
    msr sctlr_el1, x9
    isb
    ic iallu
    dsb sy
    isb
    mov sp, x20
a64_restore:
    ldr x9, [sp, #248]
    msr sp_el0, x9
    ldr x9, [sp, #256]
    msr elr_el1, x9
    ldr x9, [sp, #264]
    msr spsr_el1, x9
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldp x18, x19, [sp, #144]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldp x28, x29, [sp, #224]
    ldr x30, [sp, #240]
    add sp, sp, #272
    eret
.section .note.GNU-stack,"",%progbits
.text
.balign 4
.global psci_cpu_on
psci_cpu_on:
    mov x3, x2
    mov x2, x1
    mov x1, x0
    mov x0, #3
    movk x0, #0xc400, lsl #16
    hvc #0
    ret
.global a64_time
a64_time:
    mrs x0, cntpct_el0
    ret
.global a64_frequency
a64_frequency:
    mrs x0, cntfrq_el0
    ret
.global a64_mpidr
a64_mpidr:
    mrs x0, mpidr_el1
    ldr x1, =0xff00ffffff
    and x0, x0, x1
    ret
.global a64_prepare_context
a64_prepare_context:
    mrs x1, ttbr0_el1
    str x1, [x0, #16]
    mrs x1, tcr_el1
    str x1, [x0, #24]
    mrs x1, mair_el1
    str x1, [x0, #32]
    mrs x1, sctlr_el1
    str x1, [x0, #40]
    mrs x1, ttbr1_el1
    str x1, [x0, #48]
    mrs x1, vbar_el1
    str x1, [x0, #56]
    dc cvac, x0
    dsb sy
    ret
.global a64_ap_entry
a64_ap_entry:
    msr daifset, #15
    ldp x1, x6, [x0]
    ldp x2, x3, [x0, #16]
    ldp x4, x5, [x0, #32]
    ldp x7, x8, [x0, #48]
    msr ttbr0_el1, x2
    msr tcr_el1, x3
    msr mair_el1, x4
    msr ttbr1_el1, x7
    msr vbar_el1, x8
    dsb sy
    isb
    msr sctlr_el1, x5
    isb
    mov sp, x1
    mov x0, x6
    bl a64_ap_main
    b arch_halt
