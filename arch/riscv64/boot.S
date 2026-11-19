.option norelax
.text
.global _efi_entry
_efi_entry:
    tail efi_main
.global kernel_jump
kernel_jump:
    csrci sstatus, 2
    csrw sie, zero
    mv t0, a0
    mv a0, a1
    mv sp, a2
    csrw satp, zero
    sfence.vma
    fence.i
    jr t0
.global boot_halt
boot_halt:
    csrci sstatus, 2
1:  wfi
    j 1b
.section .note.GNU-stack,"",@progbits
