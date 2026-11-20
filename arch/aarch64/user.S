.text
.global _user_start
_user_start:
    mov x0, x19
    bl user_main
1:  b 1b

// x8 selects the syscall. x0-x2 carry arguments and results.
.global native_invoke
native_invoke:
    mov x8, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    svc #0
    str x1, [x4]
    str x2, [x5]
    ret
.section .note.GNU-stack,"",%progbits

.text
.balign 4
.global native_fault_probe
native_fault_probe:
    .inst 0
