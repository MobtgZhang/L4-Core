.text
.global _start
_start:
    cli
    cld
    // Kernel compiled without SSE; firmware FPU state is irrelevant.
    call kernel_main
1:  cli
    hlt
    jmp 1b
.global uart_putc
uart_putc:
    mov %dil, %r8b
    mov $0x3fd, %dx
    mov $1000000, %ecx
1:  in %dx, %al
    test $0x20, %al
    jnz 2f
    loop 1b
2:  mov $0x3f8, %dx
    mov %r8b, %al
    out %al, %dx
    ret
.global arch_halt
arch_halt:
    cli
1:  hlt
    jmp 1b
.global arch_test_exit
arch_test_exit:
    mov $0xf4, %dx
    mov %edi, %eax
    out %eax, %dx
    jmp arch_halt
.global cpu_relax
cpu_relax:
    pause
    ret
.section .note.GNU-stack,"",@progbits
