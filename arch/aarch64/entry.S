.text
.global _start
_start:
    msr daifset, #15
    bl kernel_main
    b arch_halt
.global uart_putc
uart_putc:
    mov x1, #0x09000000
1:  ldr w2, [x1, #0x18]
    tbnz w2, #5, 1b
    str w0, [x1]
    ret
.global arch_halt
arch_halt:
    msr daifset, #15
1:  wfi
    b 1b
.global arch_test_exit
arch_test_exit:
    b arch_halt
.global cpu_relax
cpu_relax:
    yield
    ret
.section .note.GNU-stack,"",%progbits
