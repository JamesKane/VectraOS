/* Athanor kernel image, amd64: RAM_BASE + 0x80000, identity mapped (the loader runs it flat; start.S switches to its own tables). */
ENTRY(_start)
SECTIONS {
  . = RAM_BASE + 0x80000;
  .text   : { *(.text.boot) *(.text .text.*) }
  . = ALIGN(0x1000);
  .rodata : { *(.rodata.user) *(.rodata .rodata.*) }
  . = ALIGN(0x1000);
  .data   : { *(.data .data.*) }
  . = ALIGN(4096);
  __bss_start = .;
  .bss    : { *(.bss .bss.* COMMON) }
  . = ALIGN(16);
  __bss_end = .;
  /DISCARD/ : { *(.comment) *(.eh_frame*) *(.note*) }
}
