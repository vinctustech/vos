/* A VOS user program's image. The kernel loads its PT_LOAD segments into a fresh address space
   (TTBR0) at the addresses they are linked at: text from 4 MiB, read-only data on the next page,
   then data and .bss on a page of their own, so each segment gets its own permissions. Everything
   below 4 MiB stays unmapped, so a null pointer and anything near it faults. */

ENTRY(_start)

SECTIONS
{
    . = 0x400000;

    .text : {
        KEEP(*(.text.start))
        *(.text .text.*)
    }

    . = ALIGN(4096);

    .rodata : {
        *(.rodata .rodata.*)
    }

    . = ALIGN(4096);

    .data : {
        *(.got .got.plt)
        *(.data .data.*)
    }

    .bss : ALIGN(16) {
        *(.bss .bss.*)
        *(COMMON)
    }

    /DISCARD/ : {
        *(.comment)
        *(.note .note.*)
        *(.eh_frame .eh_frame_hdr)
    }
}
