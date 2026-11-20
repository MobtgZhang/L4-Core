.option norelax
.text
.global _user_start
_user_start:
    move $a0, $s0
    bl user_main
1:  b 1b

# a7 selects the syscall. a0-a2 carry arguments and results.
.global native_invoke
native_invoke:
    move $a7, $a0
    move $a0, $a1
    move $a1, $a2
    move $a2, $a3
    syscall 0
    st.d $a1, $a4, 0
    st.d $a2, $a5, 0
    jr $ra
.section .note.GNU-stack,"",@progbits

.text
.balign 4
.global native_fault_probe
native_fault_probe:
    .word 0
