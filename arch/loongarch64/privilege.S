.option norelax
.text
.balign 4096
.global la_refill
la_refill:
    csrwr $t0, 0x8b
    csrrd $t0, 0x1b
    lddir $t0, $t0, 3
    lddir $t0, $t0, 2
    lddir $t0, $t0, 1
    ldpte $t0, 0
    ldpte $t0, 1
    tlbfill
    csrrd $t0, 0x8b
    ertn
.balign 4096
.global la_exception
la_exception:
    csrwr $sp, 0x30
    addi.d $sp, $sp, -272
    st.d $r0, $sp, 0
    st.d $r1, $sp, 8
    st.d $r2, $sp, 16
    st.d $r4, $sp, 32
    st.d $r5, $sp, 40
    st.d $r6, $sp, 48
    st.d $r7, $sp, 56
    st.d $r8, $sp, 64
    st.d $r9, $sp, 72
    st.d $r10, $sp, 80
    st.d $r11, $sp, 88
    st.d $r12, $sp, 96
    st.d $r13, $sp, 104
    st.d $r14, $sp, 112
    st.d $r15, $sp, 120
    st.d $r16, $sp, 128
    st.d $r17, $sp, 136
    st.d $r18, $sp, 144
    st.d $r19, $sp, 152
    st.d $r20, $sp, 160
    st.d $r21, $sp, 168
    st.d $r22, $sp, 176
    st.d $r23, $sp, 184
    st.d $r24, $sp, 192
    st.d $r25, $sp, 200
    st.d $r26, $sp, 208
    st.d $r27, $sp, 216
    st.d $r28, $sp, 224
    st.d $r29, $sp, 232
    st.d $r30, $sp, 240
    st.d $r31, $sp, 248
    csrrd $t0, 0x30
    st.d $t0, $sp, 24
    csrrd $t0, 0x6
    st.d $t0, $sp, 256
    csrrd $t0, 0x1
    st.d $t0, $sp, 264
    move $a0, $sp
    csrrd $a1, 0x5
    csrrd $a2, 0x7
    bl la_dispatch
    b la_restore
.global la_switch
la_switch:
    dbar 0
    csrwr $a0, 0x19
    invtlb 0, $zero, $zero
    dbar 0
    ibar 0
    jr $ra
.global finish_on_stack
finish_on_stack:
    move $sp, $a0
    bl kernel_users_finished
    b arch_halt
.global la_enter
la_enter:
    move $sp, $a0
    b la_restore
.global la_install
la_install:
    csrwr $a0, 0x19
    csrwr $zero, 0x1a
    li.w $t0, 0x11
    csrwr $t0, 0x180
    li.d $t0, 0x9000000000000011
    csrwr $t0, 0x181
    csrwr $zero, 0x182
    csrwr $zero, 0x183
    la.abs $t0, la_exception
    csrwr $t0, 0xc
    la.abs $t0, la_refill
    csrwr $t0, 0x88
    li.w $t0, ((9<<25)|(30<<20)|(9<<15)|(21<<10)|(9<<5)|12)
    csrwr $t0, 0x1c
    li.w $t0, ((9<<6)|39)
    csrwr $t0, 0x1d
    li.w $t0, 12
    csrwr $t0, 0x1e
    csrwr $t0, 0x8e
    li.w $t0, 0x100c
    li.w $t1, -1
    iocsrwr.w $t1, $t0
    li.w $t0, 0x1004
    li.w $t1, 1
    iocsrwr.w $t1, $t0
    li.w $t0, ((1<<11)|(1<<12))
    csrwr $t0, 0x4
    csrwr $zero, 2
    li.w $t0, 0xb0
    csrwr $t0, 0
    invtlb 0, $zero, $zero
    dbar 0
    ibar 0
    jr $ra
.global la_user_kick
la_user_kick:
    slli.w $t0, $a0, 16
    li.w $t1, 0x80000000
    or $t0, $t0, $t1
    li.w $t1, 0x1040
    iocsrwr.w $t0, $t1
    jr $ra
.global la_ack_user_kick
la_ack_user_kick:
    li.w $t0, 0x100c
    li.w $t1, 1
    iocsrwr.w $t1, $t0
    jr $ra
la_restore:
    ld.d $t0, $sp, 256
    csrwr $t0, 0x6
    ld.d $t0, $sp, 264
    csrwr $t0, 0x1
    addi.d $t0, $sp, 272
    csrwr $t0, 0x30
    ld.d $r1, $sp, 8
    ld.d $r2, $sp, 16
    ld.d $r4, $sp, 32
    ld.d $r5, $sp, 40
    ld.d $r6, $sp, 48
    ld.d $r7, $sp, 56
    ld.d $r8, $sp, 64
    ld.d $r9, $sp, 72
    ld.d $r10, $sp, 80
    ld.d $r11, $sp, 88
    ld.d $r12, $sp, 96
    ld.d $r13, $sp, 104
    ld.d $r14, $sp, 112
    ld.d $r15, $sp, 120
    ld.d $r16, $sp, 128
    ld.d $r17, $sp, 136
    ld.d $r18, $sp, 144
    ld.d $r19, $sp, 152
    ld.d $r20, $sp, 160
    ld.d $r21, $sp, 168
    ld.d $r22, $sp, 176
    ld.d $r23, $sp, 184
    ld.d $r24, $sp, 192
    ld.d $r25, $sp, 200
    ld.d $r26, $sp, 208
    ld.d $r27, $sp, 216
    ld.d $r28, $sp, 224
    ld.d $r29, $sp, 232
    ld.d $r30, $sp, 240
    ld.d $r31, $sp, 248
    ld.d $sp, $sp, 24
    ertn
.global la_timer
la_timer:
    ori $a0, $a0, 3
    csrwr $a0, 0x41
    jr $ra
.global la_ack_timer
la_ack_timer:
    li.w $t0, 1
    csrwr $t0, 0x44
    jr $ra
.global la_frequency
la_frequency:
    li.w $t0, 4
    cpucfg $a0, $t0
    li.w $t0, 5
    cpucfg $t1, $t0
    bstrpick.d $t0, $t1, 15, 0
    mul.d $a0, $a0, $t0
    srli.d $t1, $t1, 16
    div.du $a0, $a0, $t1
    jr $ra
.balign 4
.global la_time
la_time:
    rdtime.d $a0, $zero
    jr $ra
.global la_cpu_id
la_cpu_id:
    csrrd $a0, 0x20
    jr $ra
.global la_mail
la_mail:
    dbar 0
    slli.d $t0, $a0, 16
    li.d $t1, 0x80000000
    or $t0, $t0, $t1
    slli.d $t1, $a1, 3
    or $t0, $t0, $t1
    slli.d $t1, $a2, 32
    or $t1, $t1, $t0
    li.w $t2, 0x1048
    iocsrwr.d $t1, $t2
    srli.d $t1, $a2, 32
    slli.d $t1, $t1, 32
    or $t1, $t1, $t0
    ori $t1, $t1, 4
    iocsrwr.d $t1, $t2
    dbar 0
    li.w $t2, 0x1040
    slli.d $t0, $a0, 16
    li.d $t1, 0x80000000
    or $t0, $t0, $t1
    iocsrwr.w $t0, $t2
    jr $ra
.global la_ap_entry
la_ap_entry:
    li.w $t0, 8
    csrwr $t0, 0
    csrwr $zero, 0x4
    csrwr $zero, 0x41
    li.w $t0, 0x11
    csrwr $t0, 0x180
    csrwr $zero, 0x181
    csrwr $zero, 0x182
    csrwr $zero, 0x183
    li.w $t0, 0xb0
    csrwr $t0, 0
    la.abs $t0, la_ap_context
    ld.d $a0, $t0, 0
    ld.d $sp, $a0, 0
    bl la_ap_main
    b arch_halt
.section .note.GNU-stack,"",@progbits
