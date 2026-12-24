/* Athanor kernel image: LINK_BASE + 0x80000 (QEMU virt: 0x40080000), identity mapped (MMU on, block map). LINK_BASE: --defsym.
   layout_base is the kernel's layout (include/handoff.h): the kernel knows where it is by this symbol alone. */
ENTRY(_start)
SECTIONS {
  . = LINK_BASE + 0x80000;
  .text   : { layout_base = . - 0x80000; *(.text.boot) *(.text.vectors) *(.text .text.*) }
  . = ALIGN(0x1000);
  .rodata : { *(.rodata.user) *(.rodata .rodata.* .srodata .srodata.*) }
  /* A static PIE's tables: the loader and a warm boot read them from the file. */
  .rela.dyn : { *(.rela.dyn .rela.*) }
  .dynsym : { *(.dynsym) }
  .dynstr : { *(.dynstr) }
  .gnu.hash : { *(.gnu.hash) }
  .hash   : { *(.hash) }
  . = ALIGN(0x1000);
  .data.rel.ro : { *(.data.rel.ro .data.rel.ro.*) }
  .dynamic : { *(.dynamic) }
  .data   : { *(.data.l1_table) *(.data .data.* .sdata .sdata.*) }
  . = ALIGN(16);
  __bss_start = .;
  .bss    : { *(.bss .bss.* .sbss .sbss.* COMMON) }
  . = ALIGN(16);
  __bss_end = .;
  /DISCARD/ : { *(.comment) *(.eh_frame*) *(.note*) }
}
