.text
.global _efi_entry
_efi_entry:
    b efi_main
.global kernel_jump
kernel_jump:
    move $t0, $a0
    move $a0, $a1
    move $sp, $a2
    li.w $t1, 4
    csrxchg $zero, $t1, 0
    dbar 0
    ibar 0
    jirl $zero, $t0, 0
.global boot_halt
boot_halt:
    li.w $t0, 4
    csrxchg $zero, $t0, 0
1:  idle 0
    b 1b
.section .note.GNU-stack,"",@progbits
