.section .text.ap,"ax"
.balign 16
.global ap_begin, ap_end, ap_long, ap_jump, ap_gdtr, ap_gdt, ap_cr3, ap_stack, ap_entry
ap_begin:
.code16
    cli
    mov %cs, %ax
    mov %ax, %ds
    mov %ax, %es
    lgdt (ap_gdtr-ap_begin)
    mov %cr4, %eax
    or $0x20, %eax
    mov %eax, %cr4
    movl (ap_cr3-ap_begin), %eax
    mov %eax, %cr3
    mov $0xc0000080, %ecx
    rdmsr
    or $0x900, %eax
    wrmsr
    mov %cr0, %eax
    or $0x80000001, %eax
    mov %eax, %cr0
    .byte 0x66, 0xea
ap_jump:
    .long 0
    .word 8
.code64
ap_long:
    mov $16, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %ss
    mov ap_stack(%rip), %rsp
    xor %rbp, %rbp
    mov ap_entry(%rip), %rax
    call *%rax
1:  cli
    hlt
    jmp 1b
.balign 8
ap_gdt:
    .quad 0, 0x00af9a000000ffff, 0x00cf92000000ffff
ap_gdtr:
    .word 23
    .long 0
ap_cr3:
    .quad 0
ap_stack:
    .quad 0
ap_entry:
    .quad 0
ap_end:
.section .note.GNU-stack,"",@progbits
