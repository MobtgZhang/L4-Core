.text
.global port_out
port_out:
    mov %di, %dx
    mov %sil, %al
    out %al, %dx
    ret
.global port_in
port_in:
    mov %di, %dx
    xor %eax, %eax
    in %dx, %al
    ret
.global load_cr3
load_cr3:
    mov %rdi, %cr3
    ret
.global load_tables
load_tables:
    lgdt (%rdi)
    lidt (%rsi)
    pushq $8
    lea 1f(%rip), %rax
    push %rax
    lretq
1:  mov $16, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %ss
    xor %eax, %eax
    mov %ax, %fs
    mov %ax, %gs
    mov $40, %ax
    ltr %ax
    // Enable write protection and NX.
    mov %cr0, %rax
    or $0x10000, %rax
    mov %rax, %cr0
    mov $0xc0000080, %ecx
    rdmsr
    or $0x800, %eax
    wrmsr
    ret
.macro save
    cld
    push %rax
    push %rbx
    push %rcx
    push %rdx
    push %rbp
    push %rsi
    push %rdi
    push %r8
    push %r9
    push %r10
    push %r11
    push %r12
    push %r13
    push %r14
    push %r15
.endm
.global context_enter
context_enter:
    mov %rdi, %rsp
.global context_restore
context_restore:
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %r11
    pop %r10
    pop %r9
    pop %r8
    pop %rdi
    pop %rsi
    pop %rbp
    pop %rdx
    pop %rcx
    pop %rbx
    pop %rax
    iretq
.global isr_timer
isr_timer:
    save
    mov %rsp, %rdi
    mov $32, %esi
    and $-16, %rsp
    call interrupt_dispatch
    mov %rax, %rsp
    jmp context_restore
.global isr_syscall
isr_syscall:
    save
    mov %rsp, %rdi
    mov $128, %esi
    and $-16, %rsp
    call interrupt_dispatch
    mov %rax, %rsp
    jmp context_restore
.global isr_page_fault
isr_page_fault:
    save
    mov %rsp, %rdi
    mov %cr2, %rsi
    and $-16, %rsp
    call page_fault_dispatch
    mov %rax, %rsp
    jmp context_restore
.global isr_fatal
isr_fatal:
    cli
    mov %rsp, %rdi
    and $-16, %rsp
    call fatal_exception
1:  hlt
    jmp 1b
.global cpu_id
cpu_id:
    push %rbx
    mov $1, %eax
    cpuid
    shr $24, %ebx
    mov %ebx, %eax
    pop %rbx
    ret
.global read_msr
read_msr:
    mov %edi, %ecx
    rdmsr
    shl $32, %rdx
    or %rdx, %rax
    ret
.global read_cr3
read_cr3:
    mov %cr3, %rax
    ret
.global user_program_begin, user_program_end
.balign 4096
user_program_begin:
    .incbin "build/x86_64/user.bin"
user_program_end:
.section .note.GNU-stack,"",@progbits
.text
.global enter_task
enter_task:
    mov %rsi, %rsp
    mov %rdi, %cr3
    jmp context_restore
.text
.global timestamp
timestamp:
    rdtsc
    shl $32, %rdx
    or %rdx, %rax
    ret

# System V arguments: port in DI, value in ESI. PCI config uses 32-bit IO.
.global port_in32
port_in32:
    mov %di, %dx
    inl %dx, %eax
    ret
.global port_out32
port_out32:
    mov %di, %dx
    mov %esi, %eax
    outl %eax, %dx
    ret
