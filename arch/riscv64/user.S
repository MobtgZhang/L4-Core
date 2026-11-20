.option norelax
.text
.global _user_start
_user_start:
    mv a0, s0
    call user_main
1:  j 1b

# a7 selects the syscall. a0-a2 carry arguments and results.
.global native_invoke
native_invoke:
    mv a7, a0
    mv a0, a1
    mv a1, a2
    mv a2, a3
    ecall
    sd a1, 0(a4)
    sd a2, 0(a5)
    ret
.section .note.GNU-stack,"",@progbits

.text
.balign 4
.global native_fault_probe
native_fault_probe:
    .word 0
