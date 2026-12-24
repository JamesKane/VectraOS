/* Athanor kernel image, amd64: LINK_BASE + 0x80000, identity mapped (the loader runs it flat; start.S switches to its own tables).
   layout_base is the kernel's layout (include/handoff.h): the kernel knows where it is by this symbol alone. */
ENTRY(_start)
SECTIONS {
  . = LINK_BASE + 0x80000;
  .text   : { layout_base = . - 0x80000; *(.text.boot) *(.text .text.*) }
  . = ALIGN(0x1000);
  .rodata : { *(.rodata.user) *(.rodata .rodata.*) }
  /* A static PIE's tables: the loader and a warm boot read them from the file. */
  .rela.dyn : { *(.rela.dyn .rela.*) }
  .dynsym : { *(.dynsym) }
  .dynstr : { *(.dynstr) }
  .gnu.hash : { *(.gnu.hash) }
  .hash   : { *(.hash) }
  . = ALIGN(0x1000);
  .data.rel.ro : { *(.data.rel.ro .data.rel.ro.*) }
  .dynamic : { *(.dynamic) }
  .data   : { *(.data .data.*) }
  . = ALIGN(4096);
  __bss_start = .;
  .bss    : { *(.bss .bss.* COMMON) }
  . = ALIGN(16);
  __bss_end = .;
  /DISCARD/ : { *(.comment) *(.eh_frame*) *(.note*) }
}
