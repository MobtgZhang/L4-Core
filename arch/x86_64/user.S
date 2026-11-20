.text
.global _user_start
_user_start:
    mov %r12, %rdi
    call user_main
1:  jmp 1b

// C: number, first, second, third, receivedWord*, replyToken*.
// Kernel: rax=number; rdi/rsi/rdx=args; rax/rsi/rdx=results.
.global native_invoke
native_invoke:
    mov %rdi, %rax
    mov %rsi, %rdi
    mov %rdx, %rsi
    mov %rcx, %rdx
    int $0x80
    mov %rsi, (%r8)
    mov %rdx, (%r9)
    ret
.section .note.GNU-stack,"",@progbits

.text
.balign 4
.global native_fault_probe
native_fault_probe:
    ud2
