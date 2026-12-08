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
    or $0x10008, %rax
    mov %rax, %cr0
    mov %cr4, %rax
    and $~0x10080, %rax
    mov %rax, %cr4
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
    mov $32, %esi
    jmp dispatch_interrupt
.global isr_storage_irq
isr_storage_irq:
    save
    mov $0x51, %esi
    jmp dispatch_interrupt
.global x86_idle_irq_window
x86_idle_irq_window:
    sti
    pause
    cli
    ret
.global isr_user_kick
isr_user_kick:
    save
    mov $0xf0, %esi
dispatch_interrupt:
    mov %rsp, %rdi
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
// Each stub supplies a vector and one error word before saving GPRs. CPU
// exceptions with an architectural error code already supply the latter.
.global exception_0
exception_0:
    pushq $0
    pushq $0
    jmp exception_common
.global exception_1
exception_1:
    pushq $0
    pushq $1
    jmp exception_common
.global exception_2
exception_2:
    pushq $0
    pushq $2
    jmp exception_common
.global exception_3
exception_3:
    pushq $0
    pushq $3
    jmp exception_common
.global exception_4
exception_4:
    pushq $0
    pushq $4
    jmp exception_common
.global exception_5
exception_5:
    pushq $0
    pushq $5
    jmp exception_common
.global exception_6
exception_6:
    pushq $0
    pushq $6
    jmp exception_common
.global exception_7
exception_7:
    pushq $0
    pushq $7
    jmp exception_common
.global exception_8
exception_8:
    pushq $8
    jmp exception_common
.global exception_9
exception_9:
    pushq $0
    pushq $9
    jmp exception_common
.global exception_10
exception_10:
    pushq $10
    jmp exception_common
.global exception_11
exception_11:
    pushq $11
    jmp exception_common
.global exception_12
exception_12:
    pushq $12
    jmp exception_common
.global exception_13
exception_13:
    pushq $13
    jmp exception_common
.global exception_14
exception_14:
    pushq $14
    jmp exception_common
.global exception_15
exception_15:
    pushq $0
    pushq $15
    jmp exception_common
.global exception_16
exception_16:
    pushq $0
    pushq $16
    jmp exception_common
.global exception_17
exception_17:
    pushq $17
    jmp exception_common
.global exception_18
exception_18:
    pushq $0
    pushq $18
    jmp exception_common
.global exception_19
exception_19:
    pushq $0
    pushq $19
    jmp exception_common
.global exception_20
exception_20:
    pushq $0
    pushq $20
    jmp exception_common
.global exception_21
exception_21:
    pushq $21
    jmp exception_common
.global exception_22
exception_22:
    pushq $0
    pushq $22
    jmp exception_common
.global exception_23
exception_23:
    pushq $0
    pushq $23
    jmp exception_common
.global exception_24
exception_24:
    pushq $0
    pushq $24
    jmp exception_common
.global exception_25
exception_25:
    pushq $0
    pushq $25
    jmp exception_common
.global exception_26
exception_26:
    pushq $0
    pushq $26
    jmp exception_common
.global exception_27
exception_27:
    pushq $0
    pushq $27
    jmp exception_common
.global exception_28
exception_28:
    pushq $0
    pushq $28
    jmp exception_common
.global exception_29
exception_29:
    pushq $29
    jmp exception_common
.global exception_30
exception_30:
    pushq $30
    jmp exception_common
.global exception_31
exception_31:
    pushq $0
    pushq $31
    jmp exception_common
exception_common:
    save
    mov %rsp, %rdi
    mov %cr2, %rsi
    and $-16, %rsp
    call exception_dispatch
    mov %rax, %rsp
    jmp context_restore
.section .rodata
.balign 8
.global exception_entries
exception_entries:
    .quad exception_0
    .quad exception_1
    .quad exception_2
    .quad exception_3
    .quad exception_4
    .quad exception_5
    .quad exception_6
    .quad exception_7
    .quad exception_8
    .quad exception_9
    .quad exception_10
    .quad exception_11
    .quad exception_12
    .quad exception_13
    .quad exception_14
    .quad exception_15
    .quad exception_16
    .quad exception_17
    .quad exception_18
    .quad exception_19
    .quad exception_20
    .quad exception_21
    .quad exception_22
    .quad exception_23
    .quad exception_24
    .quad exception_25
    .quad exception_26
    .quad exception_27
    .quad exception_28
    .quad exception_29
    .quad exception_30
    .quad exception_31
.text
.global isr_fatal
.global isr_spurious
isr_spurious:
    iretq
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
.global has_x2apic
has_x2apic:
    push %rbx
    mov $1, %eax
    cpuid
    bt $21, %ecx
    setc %al
    movzbl %al, %eax
    pop %rbx
    ret
.global x86_has_1g_pages
x86_has_1g_pages:
    push %rbx
    mov $0x80000000, %eax
    cpuid
    cmp $0x80000001, %eax
    jb 1f
    mov $0x80000001, %eax
    cpuid
    bt $26, %edx
    setc %al
    jmp 2f
1:  xor %eax, %eax
2:  pop %rbx
    ret
.global read_msr
read_msr:
    mov %edi, %ecx
    rdmsr
    shl $32, %rdx
    or %rdx, %rax
    ret
.global write_msr
write_msr:
    mov %edi, %ecx
    mov %esi, %eax
    mov %rsi, %rdx
    shr $32, %rdx
    mfence
    lfence
    wrmsr
    ret
.global read_cr3
read_cr3:
    mov %cr3, %rax
    ret
.section .note.GNU-stack,"",@progbits
.text
.global enter_task
enter_task:
    mov %rsi, %rsp
    mov %rdi, %cr3
    jmp context_restore
.global finish_on_stack
finish_on_stack:
    mov %rdi, %rsp
    call kernel_users_finished
    jmp arch_halt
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
