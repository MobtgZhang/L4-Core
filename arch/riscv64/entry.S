.option norelax
.text
.global _start
_start:
    csrci sstatus, 2
    call kernel_main
    j arch_halt
.global uart_putc
uart_putc:
    li t0, 0x10000000
1:  lbu t1, 5(t0)
    andi t1, t1, 0x20
    beqz t1, 1b
    sb a0, 0(t0)
    ret
.global arch_halt
arch_halt:
    csrci sstatus, 2
1:  wfi
    j 1b
.global arch_test_exit
arch_test_exit:
    li t0, 0x100000
    li t1, 0x5555
    sw t1, 0(t0)
    j arch_halt
.global cpu_relax
cpu_relax:
    nop
    ret
.section .note.GNU-stack,"",@progbits
