.text
.global _start
_start:
    bl kernel_main
    b arch_halt
.global uart_putc
uart_putc:
    li.d $t0, 0x1fe001e0
1:  ld.bu $t1, $t0, 5
    andi $t1, $t1, 0x20
    beqz $t1, 1b
    st.b $a0, $t0, 0
    jr $ra
.global arch_halt
arch_halt:
1:  idle 0
    b 1b
.global arch_test_exit
arch_test_exit:
    b arch_halt
.global cpu_relax
cpu_relax:
    nop
    jr $ra
.section .note.GNU-stack,"",@progbits
