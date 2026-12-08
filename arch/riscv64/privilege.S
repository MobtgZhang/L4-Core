.option norelax
.text
.global riscv_trap
riscv_trap:
    csrrw sp, sscratch, sp
    beqz sp, riscv_supervisor_trap
    addi sp, sp, -272
    sd zero, 0(sp)
    sd ra, 8(sp)
    sd gp, 24(sp)
    sd tp, 32(sp)
    sd t0, 40(sp)
    sd t1, 48(sp)
    sd t2, 56(sp)
    sd s0, 64(sp)
    sd s1, 72(sp)
    sd a0, 80(sp)
    sd a1, 88(sp)
    sd a2, 96(sp)
    sd a3, 104(sp)
    sd a4, 112(sp)
    sd a5, 120(sp)
    sd a6, 128(sp)
    sd a7, 136(sp)
    sd s2, 144(sp)
    sd s3, 152(sp)
    sd s4, 160(sp)
    sd s5, 168(sp)
    sd s6, 176(sp)
    sd s7, 184(sp)
    sd s8, 192(sp)
    sd s9, 200(sp)
    sd s10, 208(sp)
    sd s11, 216(sp)
    sd t3, 224(sp)
    sd t4, 232(sp)
    sd t5, 240(sp)
    sd t6, 248(sp)
    csrr t0, sscratch
    sd t0, 16(sp)
    csrw sscratch, zero
    csrr t0, sepc
    sd t0, 256(sp)
    csrr t0, sstatus
    sd t0, 264(sp)
    mv a0, sp
    csrr a1, scause
    csrr a2, stval
    ld a3, 272(sp)
    call riscv_dispatch
    j riscv_restore
riscv_supervisor_trap:
    csrrw sp, sscratch, sp
    csrr a0, scause
    csrr a1, stval
    csrr a2, sepc
    tail riscv_kernel_trap
.global riscv_enter
riscv_enter:
    csrw satp, a1
    sfence.vma
    fence.i
    mv sp, a0
riscv_restore:
    ld t0, 256(sp)
    csrw sepc, t0
    ld t0, 264(sp)
    csrw sstatus, t0
    addi t0, sp, 272
    csrw sscratch, t0
    ld ra, 8(sp)
    ld gp, 24(sp)
    ld tp, 32(sp)
    ld t0, 40(sp)
    ld t1, 48(sp)
    ld t2, 56(sp)
    ld s0, 64(sp)
    ld s1, 72(sp)
    ld a0, 80(sp)
    ld a1, 88(sp)
    ld a2, 96(sp)
    ld a3, 104(sp)
    ld a4, 112(sp)
    ld a5, 120(sp)
    ld a6, 128(sp)
    ld a7, 136(sp)
    ld s2, 144(sp)
    ld s3, 152(sp)
    ld s4, 160(sp)
    ld s5, 168(sp)
    ld s6, 176(sp)
    ld s7, 184(sp)
    ld s8, 192(sp)
    ld s9, 200(sp)
    ld s10, 208(sp)
    ld s11, 216(sp)
    ld t3, 224(sp)
    ld t4, 232(sp)
    ld t5, 240(sp)
    ld t6, 248(sp)
    ld sp, 16(sp)
    sret
.global riscv_install
riscv_install:
    csrw stvec, a0
    csrci sip, 2
    li t0, 0x22
    csrw sie, t0
    ret
.global riscv_satp
riscv_satp:
    csrw satp, a0
    sfence.vma
    fence.i
    ret
.global finish_on_stack
finish_on_stack:
    mv sp, a0
    call kernel_users_finished
    j arch_halt
.global riscv_timer
riscv_timer:
    rdtime a0
    li t0, 100000
    add a0, a0, t0
    li a7, 0x54494d45
    li a6, 0
    ecall
    ret
.section .note.GNU-stack,"",@progbits
.text
.balign 4
.global sbi_hart_start
sbi_hart_start:
    li a7, 0x48534d
    li a6, 0
    ecall
    ret
.global sbi_user_kick
sbi_user_kick:
    li a7, 0x735049
    li a6, 0
    ecall
    ret
.global riscv_ack_user_kick
riscv_ack_user_kick:
    csrci sip, 2
    ret
.global riscv_time
riscv_time:
    rdtime a0
    ret
.global riscv_ap_entry
riscv_ap_entry:
    csrci sstatus, 2
    csrw sie, zero
    csrw satp, zero
    sfence.vma
    mv a0, a1
    ld sp, 0(a0)
    call riscv_ap_main
    j arch_halt
