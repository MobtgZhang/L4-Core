.text
.global _efi_entry
_efi_entry:
    push %rdi
    push %rsi
    sub $8, %rsp
    mov %rcx, %rdi
    mov %rdx, %rsi
    call efi_main
    add $8, %rsp
    pop %rsi
    pop %rdi
    ret
.global efi_call
efi_call:
    mov %rdi, %rax
    mov %r8, %r10
    mov %rcx, %r8
    mov %rsi, %rcx
    sub $56, %rsp
    mov %r9, 32(%rsp)
    mov %r10, %r9
    call *%rax
    add $56, %rsp
    ret
.global kernel_jump
kernel_jump:
    cli
    mov %rdi, %rax
    mov %rsi, %rdi
    mov %rdx, %rsp
    and $-16, %rsp
    xor %rbp, %rbp
    jmp *%rax
.global boot_halt
boot_halt:
    cli
1:  hlt
    jmp 1b
.section .note.GNU-stack,"",@progbits
