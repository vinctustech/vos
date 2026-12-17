/* VOS's image, for QEMU `virt`. RAM begins at 0x4000_0000 and QEMU puts the device tree at its start,
   so the image is loaded 2 MiB in, where the 1 MiB tree fits below it. The MMU is off, so the image
   is linked at the address it is loaded at. */

ENTRY(_start)

SECTIONS
{
    . = 0x40200000;
    __image_start = .;

    .text : {
        KEEP(*(.text.boot))
        *(.text .text.*)
    }

    .rodata : {
        *(.rodata .rodata.*)
    }

    .got : {
        *(.got .got.plt)
    }

    .data : {
        *(.data .data.*)
    }

    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    }

    .stack (NOLOAD) : ALIGN(4096) {
        . += 0x10000;
        __stack_top = .;
    }

    __image_end = .;

    /DISCARD/ : {
        *(.comment)
        *(.note .note.*)
        *(.eh_frame .eh_frame_hdr)
    }
}
