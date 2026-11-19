.text
.global _efi_entry
_efi_entry:
    b efi_main
.global kernel_jump
kernel_jump:
    msr daifset, #15
    mov x16, x0
    mov x0, x1
    mov sp, x2
    // Firmware mappings remain owned by the kernel until replacement.
    dsb sy
    ic iallu
    dsb sy
    isb
    br x16
.global boot_halt
boot_halt:
    msr daifset, #15
1:  wfi
    b 1b
.section .note.GNU-stack,"",%progbits
